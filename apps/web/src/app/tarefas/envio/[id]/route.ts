import { cookies } from "next/headers";
import { apiStream, catalogError } from "@/lib/api";
import { SESSION_COOKIE } from "@/lib/session-cookie";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Maior anexo aceito (vídeo); o limite de cada tipo é o banco que confere. */
const MAX_BYTES = 100 * 1024 * 1024;

/**
 * Anexo (foto, vídeo ou áudio) de uma tarefa, repassado à API em fluxo: o arquivo não fica na
 * memória da retaguarda. Esta rota fica fora do proxy (ver src/proxy.ts), por isso confere o cookie
 * aqui; a sessão e as regras continuam com a API e o banco.
 */
export async function PUT(request: Request, { params }: { params: Promise<{ id: string }> }) {
  if (!(await cookies()).has(SESSION_COOKIE)) return Response.json(catalogError("FA402"), { status: 401 });
  const { id } = await params;
  if (!UUID.test(id)) return new Response(null, { status: 404 });
  const kind = new URL(request.url).searchParams.get("kind") ?? "";
  const type = request.headers.get("content-type") ?? "";
  const length = Number(request.headers.get("content-length"));
  if (!["photo", "video", "audio"].includes(kind) || type === "" || !Number.isSafeInteger(length) || length < 1 || length > MAX_BYTES || !request.body) {
    return Response.json(catalogError("FA280"), { status: 422 });
  }
  const response = await apiStream(`/tasks/${id}/files?kind=${kind}`, {
    method: "PUT",
    headers: { "Content-Type": type, "Content-Length": String(length) },
    body: request.body,
    signal: request.signal,
  });
  return new Response(await response.text(), {
    status: response.status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}
