import { respond } from "@/lib/share/api";
import { deleteShare } from "@/lib/share/shares";

export const maxDuration = 60;

export const DELETE = (request: Request, { params }: { params: Promise<{ id: string }> }) =>
  respond(204, async () => deleteShare(request, (await params).id));
