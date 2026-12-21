import { apiFetch } from "@/lib/api";

/**
 * Uma página da planilha. Rota própria, e não ação do servidor, porque o navegador manda as ações uma de
 * cada vez: rolar a planilha pede várias páginas juntas. Os parâmetros são conferidos na API.
 */
export async function GET(request: Request) {
  const { searchParams } = new URL(request.url);
  const result = await apiFetch(`/admin/product-sheet?${searchParams.toString()}`, { timeoutMs: 30_000 });
  return Response.json(result, { headers: { "Cache-Control": "private, no-store" } });
}
