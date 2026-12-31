import { respond } from "@/lib/share/api";
import { ShareError } from "@/lib/share/errors";
import { reportShare } from "@/lib/share/shares";

export const maxDuration = 60;

export const POST = (request: Request, { params }: { params: Promise<{ id: string }> }) =>
  respond(204, async () => {
    // Another site must not be able to send reports from its visitors' addresses.
    const site = request.headers.get("sec-fetch-site");
    if (site && site !== "same-origin") {
      throw new ShareError("unauthorized", "Reports can only be sent from the share page.");
    }
    await reportShare(request, (await params).id);
  });
