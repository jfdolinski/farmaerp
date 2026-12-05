import { apiDownload } from "@/lib/api";

/** Modelo da planilha de promoções, vindo da API (uma só definição das colunas). */
export async function GET() {
  const response = await apiDownload("/admin/discount-rules/import/model");
  if (!response.ok) {
    return new Response("Não foi possível baixar o modelo. Volte à tela e tente de novo.", {
      status: response.status,
      headers: { "Content-Type": "text/plain; charset=utf-8" },
    });
  }
  return new Response(await response.text(), {
    headers: {
      "Content-Type": "text/csv; charset=utf-8",
      "Content-Disposition": 'attachment; filename="modelo-importacao-promocoes.csv"',
    },
  });
}
