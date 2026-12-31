import { IP_DAILY_BYTES, IP_DAILY_REPORTS, IP_DAILY_UPLOADS, PREFIX, SERVICE_DAILY_BYTES } from "./config";
import { ShareError } from "./errors";
import { updateJson } from "./storage";
import { visitorHash } from "./visitor";

// Daily (UTC) counters, one small JSON document each. Space is counted when an
// upload is reserved, so abandoned uploads still count. If a counter
// cannot be read or written the storage layer throws, and the request is refused.

type Counter = { count: number; bytes: number };

async function spend(key: string, bytes: number, maxCount: number, maxBytes: number, refusal: () => ShareError) {
  await updateJson<Counter>(key, (current) => {
    const next = { count: (current?.count ?? 0) + 1, bytes: (current?.bytes ?? 0) + bytes };
    // Written this way round so a damaged counter (NaN) refuses too.
    if (!(next.count <= maxCount && next.bytes <= maxBytes)) throw refusal();
    return next;
  });
}

const today = () => new Date().toISOString().slice(0, 10);

/** Best effort: a refund that fails only makes the limits stricter. */
async function refund(key: string, bytes: number) {
  await updateJson<Counter>(key, (current) =>
    current && { count: Math.max(0, current.count - 1), bytes: Math.max(0, current.bytes - bytes) },
  ).catch(() => {});
}

/**
 * Counts an upload against today's limits, then runs `prepare`. If storage
 * fails before the uploader was given anything to upload to, the space is
 * handed back, so an outage does not use up anyone's day.
 */
export async function withReservation<T>(request: Request, bytes: number, prepare: () => Promise<T>): Promise<T> {
  const day = today();
  const visitorKey = `${PREFIX}limits/${day}/upload-${visitorHash(request, `upload ${day}`)}.json`;
  const serviceKey = `${PREFIX}limits/${day}/service.json`;
  await spend(
    visitorKey,
    bytes,
    IP_DAILY_UPLOADS,
    IP_DAILY_BYTES,
    () => new ShareError("daily_limit", "You have reached today's sharing limit. Please try again tomorrow."),
  );
  try {
    await spend(
      serviceKey,
      bytes,
      Infinity,
      SERVICE_DAILY_BYTES,
      () => new ShareError("service_full", "Sharing is full for today. Please try again tomorrow."),
    );
  } catch (error) {
    // Not for service_full: refusals must stay limited per visitor.
    if (error instanceof ShareError && error.code === "unavailable") await refund(visitorKey, bytes);
    throw error;
  }
  try {
    return await prepare();
  } catch (error) {
    await Promise.all([refund(visitorKey, bytes), refund(serviceKey, bytes)]);
    throw error;
  }
}

export async function spendReport(request: Request) {
  const day = today();
  const visitor = visitorHash(request, `report ${day}`);
  await spend(
    `${PREFIX}limits/${day}/report-${visitor}.json`,
    0,
    IP_DAILY_REPORTS,
    Infinity,
    () => new ShareError("daily_limit", "You have sent too many reports today. Please try again tomorrow."),
  );
}
