import { IP_DAILY_BYTES, IP_DAILY_REPORTS, IP_DAILY_UPLOADS, PREFIX, SERVICE_DAILY_BYTES } from "./config";
import { ShareError } from "./errors";
import { updateJson } from "./storage";
import { visitorHash } from "./visitor";

// Daily (UTC) counters, one small JSON document each. Space is counted when an
// upload is reserved and never given back, so abandoned uploads still count. If
// a counter cannot be read or written the storage layer throws, and the request
// is refused.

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

export async function reserveUpload(request: Request, bytes: number) {
  const day = today();
  const visitor = visitorHash(request, `upload ${day}`);
  await spend(
    `${PREFIX}limits/${day}/upload-${visitor}.json`,
    bytes,
    IP_DAILY_UPLOADS,
    IP_DAILY_BYTES,
    () => new ShareError("daily_limit", "You have reached today's sharing limit. Please try again tomorrow."),
  );
  await spend(
    `${PREFIX}limits/${day}/service.json`,
    bytes,
    Infinity,
    SERVICE_DAILY_BYTES,
    () => new ShareError("service_full", "Sharing is full for today. Please try again tomorrow."),
  );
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
