const STATUS = {
  invalid_request: 400,
  unauthorized: 401,
  not_found: 404,
  too_large: 413,
  unsupported_type: 415,
  daily_limit: 429,
  service_full: 503,
  unavailable: 503,
} as const;

/** An error whose message is safe, and written, for the person using the app. */
export class ShareError extends Error {
  constructor(
    readonly code: keyof typeof STATUS,
    message: string,
  ) {
    super(message);
  }

  get status() {
    return STATUS[this.code];
  }
}

export const unavailable = () =>
  new ShareError("unavailable", "Sharing is unavailable right now. Please try again in a moment.");

export const notFound = () => new ShareError("not_found", "This link has expired or was deleted.");
