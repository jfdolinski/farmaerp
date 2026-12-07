import { apiFetch } from "@/lib/api";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Uma conversa do suporte: sem `after`, as mensagens mais recentes; com `after`, só as novas.
 * `read=1` marca como lida (a tela só manda com a aba visível).
 */
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  if (!UUID.test(id)) return new Response(null, { status: 404 });
  const url = new URL(request.url);
  const query = new URLSearchParams();
  const after = url.searchParams.get("after");
  if (after && /^\d{1,15}$/.test(after)) query.set("after", after);
  if (url.searchParams.get("read") === "1") query.set("read", "1");
  const suffix = query.size > 0 ? `?${query}` : "";
  const result = await apiFetch<unknown>(`/platform/support/conversations/${id}${suffix}`);
  return Response.json(result.ok ? result.data : result.error, {
    status: result.ok ? 200 : 422,
    headers: { "Cache-Control": "no-store" },
  });
}
