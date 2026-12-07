import { apiStream } from "@/lib/api";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PASS = ["content-type", "content-length", "content-range", "accept-ranges", "cache-control"];

/**
 * Anexo de uma mensagem do suporte, repassado da API em fluxo com a sessão de quem pediu. O trecho
 * pedido (`Range`, usado pelo vídeo e pelo áudio) segue para a API e a resposta parcial volta igual.
 */
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  if (!UUID.test(id)) return new Response(null, { status: 404 });
  const range = request.headers.get("range");
  const response = await apiStream(`/platform/support/messages/${id}/file`, {
    headers: range ? { Range: range } : {},
    signal: request.signal,
  });
  const headers = new Headers({ "X-Content-Type-Options": "nosniff" });
  for (const name of PASS) {
    const value = response.headers.get(name);
    if (value) headers.set(name, value);
  }
  // Resposta que veio comprimida já chega aberta aqui: o tamanho declarado não vale mais.
  if (response.headers.get("content-encoding")) headers.delete("content-length");
  if (response.status !== 200 && response.status !== 206) {
    // Erro do catálogo (anexo expirado, sessão): segue como veio, sem guardar em cache.
    headers.set("Cache-Control", "no-store");
    headers.delete("content-length");
    return new Response(await response.text(), { status: response.status, headers });
  }
  return new Response(response.body, { status: response.status, headers });
}
