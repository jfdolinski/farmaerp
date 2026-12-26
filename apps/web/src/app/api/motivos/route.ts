import type { NextRequest } from "next/server";
import { apiFetch } from "@/lib/api";
import type { ReasonOption } from "../../motivos-padrao/places";

/** Motivos padrão para os campos das telas, com a sessão de quem pede. */
export async function GET(request: NextRequest) {
  const area = request.nextUrl.searchParams.get("plataforma") === "1" ? "platform" : "admin";
  const result = await apiFetch<ReasonOption[]>(`/${area}/standard-reasons/options`);
  // Falhou: o campo continua funcionando com o texto digitado.
  return Response.json(result.ok ? result.data : null, { status: result.ok ? 200 : 503, headers: { "Cache-Control": "no-store" } });
}
