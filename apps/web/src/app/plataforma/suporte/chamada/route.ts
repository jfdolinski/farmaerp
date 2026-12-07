import { apiFetch } from "@/lib/api";

/**
 * A chamada tocando ou em andamento deste atendente (call nulo: nenhuma). É por esta consulta, feita
 * pela tela a cada poucos segundos, que o atendente fica sabendo que a pessoa está ligando.
 */
export async function GET() {
  const result = await apiFetch<unknown>("/platform/support/call");
  return Response.json(result.ok ? result.data : result.error, {
    status: result.ok ? 200 : 422,
    headers: { "Cache-Control": "no-store" },
  });
}
