// Everything tunable about shared captures. The owner pays the storage bill, so
// the limits live here as named constants. MB and GB are decimal.

const MB = 1_000_000;
const GB = 1_000_000_000;

export const SITE_URL = "https://www.macaveli.com";

/** The bucket's 30-day lifecycle rule only covers this prefix. */
export const PREFIX = "s/";
export const RETENTION_MS = 30 * 24 * 60 * 60 * 1000;

export const MAX_IMAGE_BYTES = 25 * MB;
export const MAX_RECORDING_BYTES = 5 * GB;

export const IP_DAILY_UPLOADS = 100;
export const IP_DAILY_BYTES = 10 * GB;
export const SERVICE_DAILY_BYTES = 100 * GB;

export const REPORTS_TO_HIDE = 3;
export const IP_DAILY_REPORTS = 20;

/** GIF and MP4 files above this use a multipart upload. */
export const SINGLE_PUT_MAX_BYTES = 50 * MB;
/** S3 needs at least 5 MiB per part and at most 10,000 parts. */
export const PART_BYTES = 16 * 1024 * 1024;
export const MAX_PARTS_PER_REQUEST = 100;

/** An upload not completed by then is dead. R2 may have dropped its parts. */
export const UPLOAD_WINDOW_MS = 24 * 60 * 60 * 1000;

// How long presigned URLs last, in seconds.
export const PUT_URL_TTL = 15 * 60;
export const PART_URL_TTL = 60 * 60;
export const VIEW_URL_TTL = 60 * 60;
export const DOWNLOAD_URL_TTL = 5 * 60;

export const KINDS = ["screenshot", "recording"] as const;
export type Kind = (typeof KINDS)[number];

const ascii = (bytes: Uint8Array, from: number, to: number) =>
  String.fromCharCode(...bytes.subarray(from, to));

// HEIC, AVIF and QuickTime files share MP4's "ftyp" box, so tell them apart by brand.
const NOT_MP4_BRANDS = new Set(["heic", "heix", "heim", "heis", "hevc", "mif1", "msf1", "avif", "avis", "qt  "]);

type MediaType = {
  extension: string;
  maxBytes: number;
  multipart: boolean;
  /** Do the file's first bytes really belong to this type? */
  matches: (head: Uint8Array) => boolean;
};

export const MEDIA_TYPES = {
  "image/png": {
    extension: "png",
    maxBytes: MAX_IMAGE_BYTES,
    multipart: false,
    matches: (h) => ascii(h, 0, 8) === "\x89PNG\r\n\x1a\n",
  },
  "image/jpeg": {
    extension: "jpg",
    maxBytes: MAX_IMAGE_BYTES,
    multipart: false,
    matches: (h) => ascii(h, 0, 3) === "\xff\xd8\xff",
  },
  "image/gif": {
    extension: "gif",
    maxBytes: MAX_RECORDING_BYTES,
    multipart: true,
    matches: (h) => ["GIF87a", "GIF89a"].includes(ascii(h, 0, 6)),
  },
  "video/mp4": {
    extension: "mp4",
    maxBytes: MAX_RECORDING_BYTES,
    multipart: true,
    matches: (h) => ascii(h, 4, 8) === "ftyp" && !NOT_MP4_BRANDS.has(ascii(h, 8, 12)),
  },
} satisfies Record<string, MediaType>;

export type ContentType = keyof typeof MEDIA_TYPES;

export const isContentType = (value: unknown): value is ContentType =>
  typeof value === "string" && Object.hasOwn(MEDIA_TYPES, value);
