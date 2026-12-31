import { readBody, respond } from "@/lib/share/api";
import { presignParts } from "@/lib/share/shares";

export const POST = (request: Request, { params }: { params: Promise<{ id: string }> }) =>
  respond(200, async () => presignParts(request, (await params).id, await readBody(request)));
