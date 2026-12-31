import { readBody, respond } from "@/lib/share/api";
import { completeShare } from "@/lib/share/shares";

export const maxDuration = 60;

export const POST = (request: Request, { params }: { params: Promise<{ id: string }> }) =>
  respond(200, async () => completeShare(request, (await params).id, await readBody(request)));
