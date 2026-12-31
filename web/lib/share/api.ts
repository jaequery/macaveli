import { ShareError, unavailable } from "./errors";

const NO_STORE = { "Cache-Control": "no-store" };

/** Runs an API handler and turns whatever it throws into the JSON error shape. */
export async function respond(status: number, handler: () => Promise<unknown>): Promise<Response> {
  try {
    const result = await handler();
    return result === undefined
      ? new Response(null, { status, headers: NO_STORE })
      : Response.json(result, { status, headers: NO_STORE });
  } catch (thrown) {
    if (!(thrown instanceof ShareError)) {
      console.error("share api: unexpected error", thrown instanceof Error ? thrown.name : "unknown");
    }
    const error = thrown instanceof ShareError ? thrown : unavailable();
    return Response.json({ error: error.code, message: error.message }, { status: error.status, headers: NO_STORE });
  }
}

/** The request's JSON object. An empty body counts as `{}`. */
export async function readBody(request: Request): Promise<Record<string, unknown>> {
  try {
    const body: unknown = JSON.parse((await request.text()) || "{}");
    if (body && typeof body === "object" && !Array.isArray(body)) return body as Record<string, unknown>;
  } catch {
    // Falls through to the refusal below.
  }
  throw new ShareError("invalid_request", "The request body must be a JSON object.");
}
