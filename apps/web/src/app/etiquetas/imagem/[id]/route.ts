import { apiDownload } from "@/lib/api";

/** Repassa a imagem da etiqueta da API, com a sessão de quem pediu. O conteúdo de um id nunca muda. */
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  if (!/^[0-9a-f-]{36}$/i.test(id)) return new Response(null, { status: 404 });
  const etag = request.headers.get("if-none-match");
  const response = await apiDownload(`/admin/label-images/${id}`, etag ? { "If-None-Match": etag } : {});
  const headers = new Headers();
  for (const name of ["etag", "cache-control", "content-type"]) {
    const value = response.headers.get(name);
    if (value) headers.set(name, value);
  }
  if (response.status === 304) return new Response(null, { status: 304, headers });
  if (!response.ok) return new Response(null, { status: response.status === 503 ? 503 : 404 });
  return new Response(await response.arrayBuffer(), { headers });
}
