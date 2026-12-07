import { apiFetch } from "@/lib/api";

/** A fila do suporte, consultada pela tela a cada poucos segundos. Quem barra é a API (só a plataforma). */
export async function GET() {
  const result = await apiFetch<unknown>("/platform/support/queue");
  return Response.json(result.ok ? result.data : result.error, {
    status: result.ok ? 200 : 422,
    headers: { "Cache-Control": "no-store" },
  });
}
