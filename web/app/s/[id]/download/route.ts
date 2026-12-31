import { redirectToFile } from "@/lib/share/shares";

export const GET = async (request: Request, { params }: { params: Promise<{ id: string }> }) =>
  redirectToFile(request, (await params).id, "attachment");
