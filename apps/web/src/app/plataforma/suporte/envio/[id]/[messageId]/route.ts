import { cookies } from "next/headers";
import { apiStream, catalogError } from "@/lib/api";
import { SESSION_COOKIE } from "@/lib/session-cookie";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Maior anexo aceito (vídeo); o limite de cada tipo é o banco que confere. */
const MAX_BYTES = 50 * 1024 * 1024;

/**
 * Anexo (imagem, áudio ou vídeo) de uma resposta do suporte, repassado à API em fluxo: o arquivo não
 * fica na memória da retaguarda. Esta rota fica fora do proxy (ver src/proxy.ts), por isso confere o
 * cookie aqui; a sessão e as regras continuam com a API e o banco.
 */
export async function PUT(request: Request, { params }: { params: Promise<{ id: string; messageId: string }> }) {
  if (!(await cookies()).has(SESSION_COOKIE)) return Response.json(catalogError("FA402"), { status: 401 });
  const { id, messageId } = await params;
  if (!UUID.test(id) || !UUID.test(messageId)) return new Response(null, { status: 404 });
  const url = new URL(request.url);
  const kind = url.searchParams.get("kind") ?? "";
  const duration = url.searchParams.get("duration");
  const type = request.headers.get("content-type") ?? "";
  const length = Number(request.headers.get("content-length"));
  if (!["image", "audio", "video"].includes(kind) || type === "") {
    return Response.json(catalogError("FA594"), { status: 415 });
  }
  if (!Number.isSafeInteger(length) || length < 1 || !request.body) {
    return Response.json(catalogError("FA005"), { status: 400 });
  }
  if (length > MAX_BYTES) return Response.json(catalogError("FA595"), { status: 413 });
  const query = new URLSearchParams({ kind });
  if (duration && /^\d{1,5}$/.test(duration)) query.set("duration", duration);
  const response = await apiStream(`/platform/support/conversations/${id}/messages/${messageId}/file?${query}`, {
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
