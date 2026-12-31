import { readBody, respond } from "@/lib/share/api";
import { createShare } from "@/lib/share/shares";

export const maxDuration = 60;

export const POST = (request: Request) =>
  respond(201, async () => createShare(request, await readBody(request)));
