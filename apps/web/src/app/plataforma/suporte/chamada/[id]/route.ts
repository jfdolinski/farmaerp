import { apiFetch } from "@/lib/api";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * A situação de uma chamada e os recados de conexão que o outro lado deixou depois de `after`.
 * A tela consulta de segundo em segundo enquanto a chamada toca ou está em andamento; a consulta
 * também diz à central que este lado continua presente.
 */
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  if (!UUID.test(id)) return new Response(null, { status: 404 });
  const after = new URL(request.url).searchParams.get("after");
  const suffix = after && /^\d{1,15}$/.test(after) ? `?after=${after}` : "";
  const result = await apiFetch<unknown>(`/platform/support/calls/${id}${suffix}`);
  return Response.json(result.ok ? result.data : result.error, {
    status: result.ok ? 200 : 422,
    headers: { "Cache-Control": "no-store" },
  });
}
