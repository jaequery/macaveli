import { AwsV4Signer } from "aws4fetch";
import { unavailable } from "./errors";

// A thin S3 client for the private R2 bucket. Credentials are read per request,
// so the build and every other page work without them. Failures are logged by
// operation and status only: URLs carry signatures and must never be logged.

// Vercel stops a function after 60 seconds, so these must add up to less.
const REQUEST_TIMEOUT_MS = 5_000;
/** Joining hundreds of parts can take a while. */
const JOIN_TIMEOUT_MS = 35_000;
/** How long to queue for a busy document. */
const WRITE_BUDGET_MS = 20_000;
const REQUEST_ATTEMPTS = 3;

function settings() {
  const accessKeyId = process.env.R2_ACCESS_KEY_ID;
  const secretAccessKey = process.env.R2_SECRET_ACCESS_KEY;
  if (!accessKeyId || !secretAccessKey) throw unavailable();
  const endpoint =
    process.env.R2_ENDPOINT || "https://9c118b4247b8adf2d723fc81f86ef5fe.r2.cloudflarestorage.com";
  const bucket = process.env.R2_BUCKET || "macaveli";
  return { base: `${endpoint}/${bucket}/`, accessKeyId, secretAccessKey, service: "s3", region: "auto" };
}

/** The server-side secret that keyed hashes are derived from. */
export const storageSecret = () => settings().secretAccessKey;

function failed(operation: string, detail: string | number): Error {
  console.error(`share storage: ${operation} failed (${detail})`);
  return unavailable();
}

type Init = { method?: string; headers?: Record<string, string>; body?: string };

async function request(operation: string, path: string, init: Init = {}, timeout = REQUEST_TIMEOUT_MS) {
  const { base, ...credentials } = settings();
  const signal = AbortSignal.timeout(timeout);
  for (let attempt = 1; ; attempt++) {
    try {
      const signed = await new AwsV4Signer({ ...credentials, ...init, url: base + path }).sign();
      // Not aws4fetch's own client: it passes a Request object, which Next's
      // fetch sends without the Content-Length that S3 insists on.
      const response = await fetch(signed.url, {
        method: signed.method,
        headers: signed.headers,
        body: init.body,
        cache: "no-store",
        signal,
      });
      // Read the body here so the timeout covers it too.
      const body = new Uint8Array(await response.arrayBuffer());
      if (response.status < 500 || attempt === REQUEST_ATTEMPTS) {
        return { status: response.status, ok: response.ok, headers: response.headers, body };
      }
    } catch (error) {
      if (signal.aborted || attempt === REQUEST_ATTEMPTS) {
        throw failed(operation, error instanceof Error ? error.name : "unknown");
      }
    }
    await sleep(100 * attempt);
  }
}

export const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const text = (body: Uint8Array) => new TextDecoder().decode(body);

// ---------------------------------------------------------------------------
// JSON documents, written with compare-and-swap
// ---------------------------------------------------------------------------

async function readJson<T>(key: string): Promise<{ value: T; etag: string } | null> {
  const response = await request("read", key);
  if (response.status === 404) return null;
  const etag = response.headers.get("etag")?.replace(/^W\//, "");
  if (!response.ok || !etag) throw failed("read", response.status);
  try {
    return { value: JSON.parse(text(response.body)) as T, etag };
  } catch {
    throw failed("read", "bad JSON");
  }
}

export const getJson = async <T>(key: string) => (await readJson<T>(key))?.value ?? null;

/**
 * Atomically replaces a document with `change(current)`. `change` may run more
 * than once, may throw to refuse, and returns null to leave things as they are.
 */
export async function updateJson<T>(key: string, change: (current: T | null) => T | null): Promise<T | null> {
  const deadline = Date.now() + WRITE_BUDGET_MS;
  for (let attempt = 0; Date.now() < deadline; attempt++) {
    const current = await readJson<T>(key);
    const next = change(current?.value ?? null);
    if (next === null) return current?.value ?? null;

    const response = await request("write", key, {
      method: "PUT",
      body: JSON.stringify(next),
      headers: {
        "content-type": "application/json",
        ...(current ? { "if-match": current.etag } : { "if-none-match": "*" }),
      },
    });
    if (response.ok) return next;
    // 412 and 409: someone else wrote first. 429: R2 takes about one write a
    // second per key. 404: the document went away in between.
    if (![404, 409, 412, 429].includes(response.status)) throw failed("write", response.status);
    await sleep(Math.random() * Math.min(2000, 100 * 2 ** attempt));
  }
  throw failed("write", "too much contention");
}

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

/** Size and first bytes of a stored file, or null when there is none. */
export async function inspectFile(key: string): Promise<{ size: number; head: Uint8Array } | null> {
  const response = await request("inspect", key, { headers: { range: "bytes=0-31" } });
  if (response.status === 404) return null;
  const size = Number(response.headers.get("content-range")?.split("/")[1]);
  if (response.status !== 206 || !Number.isSafeInteger(size)) throw failed("inspect", response.status);
  return { size, head: response.body };
}

export async function deleteFile(key: string) {
  const response = await request("delete", key, { method: "DELETE" });
  if (!response.ok && response.status !== 404) throw failed("delete", response.status);
}

/** A URL that allows exactly one request: this method, these headers, this long. */
export async function presign(
  method: string,
  key: string,
  ttl: number,
  { query = {}, headers = {} }: { query?: Record<string, string>; headers?: Record<string, string> } = {},
): Promise<string> {
  const { base, ...credentials } = settings();
  const url = new URL(base + key);
  url.searchParams.set("X-Amz-Expires", String(ttl));
  for (const [name, value] of Object.entries(query)) url.searchParams.set(name, value);
  const signed = await new AwsV4Signer({
    ...credentials,
    method,
    url: url.toString(),
    headers,
    signQuery: true,
    allHeaders: true, // content-length and content-type are skipped otherwise
  }).sign();
  return signed.url.toString().replaceAll("+", "%20");
}

// ---------------------------------------------------------------------------
// Multipart uploads
// ---------------------------------------------------------------------------

export async function startMultipart(key: string, contentType: string): Promise<string> {
  const response = await request("start multipart", `${key}?uploads=`, {
    method: "POST",
    headers: { "content-type": contentType },
  });
  const uploadId = /<UploadId>([^<]+)<\/UploadId>/.exec(text(response.body))?.[1];
  if (!response.ok || !uploadId) throw failed("start multipart", response.status);
  return uploadId;
}

/** "rejected" means the listed parts are not all there; the upload stays open. */
export async function joinMultipart(
  key: string,
  uploadId: string,
  etags: string[],
): Promise<"joined" | "rejected" | "gone"> {
  const parts = etags.map((etag, i) => `<Part><PartNumber>${i + 1}</PartNumber><ETag>"${etag}"</ETag></Part>`);
  const response = await request(
    "join multipart",
    `${key}?uploadId=${encodeURIComponent(uploadId)}`,
    { method: "POST", body: `<CompleteMultipartUpload>${parts.join("")}</CompleteMultipartUpload>` },
    JOIN_TIMEOUT_MS,
  );
  if (response.status === 404) return "gone";
  if (response.status === 400) return "rejected";
  // S3 can report a failure inside a 200 response.
  if (!response.ok || text(response.body).includes("<Error>")) throw failed("join multipart", response.status);
  return "joined";
}

export async function abortMultipart(key: string, uploadId: string) {
  const response = await request("abort multipart", `${key}?uploadId=${encodeURIComponent(uploadId)}`, {
    method: "DELETE",
  });
  if (!response.ok && response.status !== 404) throw failed("abort multipart", response.status);
}
