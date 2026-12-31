import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import {
  type ContentType,
  DOWNLOAD_URL_TTL,
  isContentType,
  type Kind,
  KINDS,
  MAX_PARTS_PER_REQUEST,
  MEDIA_TYPES,
  PART_BYTES,
  PART_URL_TTL,
  PREFIX,
  PUT_URL_TTL,
  REPORTS_TO_HIDE,
  RETENTION_MS,
  SINGLE_PUT_MAX_BYTES,
  SITE_URL,
  UPLOAD_WINDOW_MS,
  VIEW_URL_TTL,
} from "./config";
import { notFound, ShareError, unavailable } from "./errors";
import { spendReport, withReservation } from "./limits";
import {
  abortMultipart,
  deleteFile,
  getJson,
  inspectFile,
  joinMultipart,
  presign,
  sleep,
  startMultipart,
  storageSecret,
  updateJson,
} from "./storage";
import { visitorHash } from "./visitor";

// One share is two objects: s/files/<id>/file, the capture itself, and
// s/files/<id>/share.json, this record. The record alone decides whether a link
// works. "deleted" records stay behind so that repeating a delete is harmless
// and an upload that was still running can never bring the link back.

export type Share = {
  id: string;
  status: "pending" | "ready" | "deleted";
  contentType: ContentType;
  kind: Kind;
  size: number;
  createdAt: string;
  expiresAt: string;
  tokenHash: string;
  uploadId?: string;
  /** Keyed hashes of the visitors who reported it. */
  reporters: string[];
};

const ID = /^[A-Za-z0-9_-]{16}$/;
const fileKey = (id: string) => `${PREFIX}files/${id}/file`;
const recordKey = (id: string) => `${PREFIX}files/${id}/share.json`;
const sha256 = (value: string) => createHash("sha256").update(value).digest();
const invalid = (message: string) => new ShareError("invalid_request", message);
const isExpired = (share: Share) => !(Date.now() < Date.parse(share.expiresAt));
const isAbandoned = (share: Share) =>
  share.status === "pending" && !(Date.now() < Date.parse(share.createdAt) + UPLOAD_WINDOW_MS);
const partCount = (share: Share) => Math.ceil(share.size / PART_BYTES);
const publicFields = ({ id, expiresAt }: Share) => ({ id, url: `${SITE_URL}/s/${id}`, expiresAt });

function update(id: string, change: (share: Share) => Share | null) {
  return updateJson<Share>(recordKey(id), (share) => {
    if (!share) throw notFound();
    return change(share);
  }) as Promise<Share>;
}

/** The share, if whoever is asking holds its delete token. */
async function authorize(request: Request, id: string): Promise<Share> {
  storageSecret(); // Not configured is "unavailable", whatever the ID.
  const share = ID.test(id) ? await getJson<Share>(recordKey(id)) : null;
  if (!share) throw notFound();
  const token = /^Bearer (\S+)$/i.exec(request.headers.get("authorization") ?? "")?.[1] ?? "";
  if (!timingSafeEqual(sha256(token), Buffer.from(share.tokenHash, "base64url"))) {
    throw new ShareError("unauthorized", "That delete token does not match this link.");
  }
  return share;
}

export async function createShare(request: Request, body: Record<string, unknown>) {
  storageSecret();
  const { contentType, size } = body;
  const kind = KINDS.find((k) => k === body.kind);
  if (!isContentType(contentType)) {
    throw new ShareError("unsupported_type", "Only PNG, JPEG, GIF and MP4 files can be shared.");
  }
  if (!kind) throw invalid("kind must be screenshot or recording.");
  if (typeof size !== "number" || !Number.isSafeInteger(size) || size < 1) {
    throw invalid("size must be the file size in bytes.");
  }
  const type = MEDIA_TYPES[contentType];
  if (size > type.maxBytes) {
    const limit = type.maxBytes >= 1e9 ? `${type.maxBytes / 1e9} GB` : `${type.maxBytes / 1e6} MB`;
    throw new ShareError("too_large", `This file is too large to share. The limit is ${limit}.`);
  }

  return withReservation(request, size, () => prepareUpload(contentType, kind, size));
}

async function prepareUpload(contentType: ContentType, kind: Kind, size: number) {
  const id = randomBytes(12).toString("base64url");
  const deleteToken = randomBytes(32).toString("base64url");
  const now = Date.now();
  const multipart = MEDIA_TYPES[contentType].multipart && size > SINGLE_PUT_MAX_BYTES;
  const share: Share = {
    id,
    status: "pending",
    contentType,
    kind,
    size,
    createdAt: new Date(now).toISOString(),
    expiresAt: new Date(now + RETENTION_MS).toISOString(),
    tokenHash: sha256(deleteToken).toString("base64url"),
    ...(multipart && { uploadId: await startMultipart(fileKey(id), contentType) }),
    reporters: [],
  };
  await updateJson<Share>(recordKey(id), () => share);

  const created = { ...publicFields(share), deleteToken };
  if (multipart) return { ...created, multipart: { partSize: PART_BYTES, partCount: partCount(share) } };

  // "If-None-Match: *" makes the URL create-only, so the file cannot be swapped
  // for another one after it has been checked.
  // The storage class is fixed because others charge for every view.
  const uploadHeaders = { "Content-Type": contentType, "If-None-Match": "*", "x-amz-storage-class": "STANDARD" };
  const uploadUrl = await presign("PUT", fileKey(id), PUT_URL_TTL, {
    headers: { ...uploadHeaders, "Content-Length": String(size) },
  });
  return { ...created, uploadUrl, uploadHeaders };
}

export async function presignParts(request: Request, id: string, body: Record<string, unknown>) {
  const share = await authorize(request, id);
  const { uploadId } = share;
  if (share.status !== "pending" || isAbandoned(share)) throw notFound();
  if (!uploadId) throw invalid("This upload does not use parts.");
  const count = partCount(share);
  const numbers = body.partNumbers;
  if (
    !Array.isArray(numbers) ||
    numbers.length < 1 ||
    numbers.length > MAX_PARTS_PER_REQUEST ||
    !numbers.every((n) => Number.isInteger(n) && n >= 1 && n <= count)
  ) {
    throw invalid(`partNumbers must list 1 to ${MAX_PARTS_PER_REQUEST} part numbers between 1 and ${count}.`);
  }
  const parts = await Promise.all(
    numbers.map(async (partNumber: number) => {
      const size = partNumber < count ? PART_BYTES : share.size - PART_BYTES * (count - 1);
      const uploadUrl = await presign("PUT", fileKey(id), PART_URL_TTL, {
        query: { partNumber: String(partNumber), uploadId },
        headers: { "Content-Length": String(size) },
      });
      return { partNumber, size, uploadUrl };
    }),
  );
  return { parts };
}

/** Part ETags in order, from `{ parts: [{ partNumber, etag }] }`. */
function readEtags(body: Record<string, unknown>, count: number): string[] {
  const parts: unknown[] = Array.isArray(body.parts) ? body.parts : [];
  const etags = new Map<unknown, string>();
  for (const part of parts) {
    const { partNumber, etag } = (part ?? {}) as Record<string, unknown>;
    const value = typeof etag === "string" ? /^"?([\w+/=.:-]{1,256})"?$/.exec(etag)?.[1] : undefined;
    if (value) etags.set(partNumber, value);
  }
  const ordered = Array.from({ length: count }, (_, i) => etags.get(i + 1));
  if (parts.length !== count || !ordered.every((etag) => etag !== undefined)) {
    throw invalid(`parts must list the partNumber and etag of all ${count} parts.`);
  }
  return ordered;
}

async function removeFile(share: Share) {
  const results = await Promise.allSettled([
    share.uploadId && abortMultipart(fileKey(share.id), share.uploadId),
    deleteFile(fileKey(share.id)),
  ]);
  if (results.some((result) => result.status === "rejected")) throw unavailable();
}

const markDeleted = (id: string) =>
  update(id, (share) => (share.status === "deleted" ? null : { ...share, status: "deleted" }));

export async function completeShare(request: Request, id: string, body: Record<string, unknown>) {
  const share = await authorize(request, id);
  if (share.status === "deleted" || isExpired(share) || isAbandoned(share)) throw notFound();
  if (share.status === "ready") return publicFields(share);

  let file = null;
  if (share.uploadId) {
    const joined = await joinMultipart(fileKey(id), share.uploadId, readEtags(body, partCount(share)));
    file = await inspectFile(fileKey(id));
    // When requests overlap, the parts can be taken a moment before the joined
    // file shows up.
    for (let tries = 0; !file && joined !== "rejected" && tries < 3; tries++) {
      await sleep(1000);
      file = await inspectFile(fileKey(id));
    }
    if (!file && joined === "rejected") {
      throw invalid("Some parts are missing or do not match. Upload them again.");
    }
    if (!file) throw unavailable();
  }

  file ??= await inspectFile(fileKey(id));
  if (!file) throw new ShareError("not_found", "The file has not been uploaded yet.");
  const sizeMatches = file.size === share.size;
  if (!sizeMatches || !MEDIA_TYPES[share.contentType].matches(file.head)) {
    await markDeleted(id);
    await removeFile(share);
    throw sizeMatches
      ? new ShareError("unsupported_type", "The file's contents do not match its type, so it was deleted.")
      : invalid("The file's size does not match, so it was deleted.");
  }

  const updated = await update(id, (current) => (current.status === "pending" ? { ...current, status: "ready" } : null));
  if (updated.status === "deleted") {
    await removeFile(share); // Deleted while this request was running.
    throw notFound();
  }
  return publicFields(updated);
}

export async function deleteShare(request: Request, id: string) {
  await authorize(request, id);
  await removeFile(await markDeleted(id)); // The link stops working first.
}

/** The share behind a public link, or null when that link should not work. */
export async function getVisibleShare(id: string): Promise<Share | null> {
  storageSecret();
  const share = ID.test(id) ? await getJson<Share>(recordKey(id)) : null;
  return share && isVisible(share) ? share : null;
}

const isVisible = (share: Share) =>
  share.status === "ready" && !isExpired(share) && share.reporters.length < REPORTS_TO_HIDE;

export async function reportShare(request: Request, id: string) {
  if (!(await getVisibleShare(id))) throw notFound();
  await spendReport(request);
  const reporter = visitorHash(request, `reporter ${id}`);
  await update(id, (share) =>
    share.reporters.includes(reporter) || !isVisible(share)
      ? null
      : { ...share, reporters: [...share.reporters, reporter] },
  );
}

/** Redirects to a short-lived URL for the file, with its type and name fixed. */
export async function redirectToFile(request: Request, id: string, disposition: "inline" | "attachment") {
  const headers = { "Cache-Control": "no-store", "X-Robots-Tag": "noindex, nofollow" };
  try {
    const share = await getVisibleShare(id);
    if (!share) throw notFound();
    const filename = `macaveli-${share.kind}-${share.createdAt.slice(0, 10)}.${MEDIA_TYPES[share.contentType].extension}`;
    const ttl = disposition === "inline" ? VIEW_URL_TTL : DOWNLOAD_URL_TTL;
    const url = await presign(request.method, fileKey(id), ttl, {
      query: {
        "response-content-type": share.contentType,
        "response-content-disposition": `${disposition}; filename="${filename}"`,
      },
    });
    return new Response(null, { status: 302, headers: { ...headers, Location: url } });
  } catch (error) {
    if (!(error instanceof ShareError)) throw error;
    return new Response(error.message, { status: error.status, headers });
  }
}
