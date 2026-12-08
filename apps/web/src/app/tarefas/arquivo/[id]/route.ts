import { apiStream } from "@/lib/api";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PASS = ["content-type", "content-length", "content-range", "accept-ranges"];

/**
 * Anexo de uma tarefa, repassado da API em fluxo com a sessão de quem pediu. O trecho pedido
 * (`Range`, usado pelo vídeo e pelo áudio) segue para a API e a resposta parcial volta igual.
 */
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  if (!UUID.test(id)) return new Response(null, { status: 404 });
  const range = request.headers.get("range");
  const response = await apiStream(`/tasks/files/${id}`, { headers: range ? { Range: range } : {}, signal: request.signal });
  if (response.status !== 200 && response.status !== 206) {
    return new Response("Não foi possível abrir o anexo. Volte à tarefa e tente de novo.", {
      status: response.status,
      headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" },
    });
  }
  const headers = new Headers({
    "X-Content-Type-Options": "nosniff", "Content-Security-Policy": "sandbox; default-src 'none'", "Content-Disposition": "inline", "Cache-Control": "private, no-store",
  });
  for (const name of PASS) {
    const value = response.headers.get(name);
    if (value) headers.set(name, value);
  }
  if (response.headers.get("content-encoding")) headers.delete("content-length");
  return new Response(response.body, { status: response.status, headers });
}
