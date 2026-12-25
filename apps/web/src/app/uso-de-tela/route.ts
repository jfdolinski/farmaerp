import { apiFetch } from "@/lib/api";

/** Repassa à API a tela aberta (ver shell/usage.ts). Responde sempre 204: a contagem nunca vira erro na tela. */
export async function POST(request: Request): Promise<Response> {
  const body: unknown = await request.json().catch(() => null);
  if (body && typeof body === "object") {
    const { screen, tab } = body as Record<string, unknown>;
    if (typeof screen === "string") await apiFetch("/screen-usage", { method: "POST", body: { screen, tab }, timeoutMs: 5_000 });
  }
  return new Response(null, { status: 204 });
}
