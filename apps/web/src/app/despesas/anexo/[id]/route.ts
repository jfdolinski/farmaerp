import { apiDownload } from "@/lib/api";

/**
 * Repassa um anexo de fatura recebida por e-mail, com a sessão de quem pediu. O arquivo veio de
 * fora: sai com os cabeçalhos da API (sem rodar nada e sem o navegador adivinhar o tipo).
 */
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  const response = await apiDownload(`/admin/expenses/files/${encodeURIComponent(id)}`, {}, 30_000);
  if (!response.ok) {
    return new Response("Não foi possível abrir o anexo. Volte à despesa e tente de novo.", {
      status: response.status,
      headers: { "Content-Type": "text/plain; charset=utf-8" },
    });
  }
  return new Response(response.body, {
    headers: {
      "Content-Type": response.headers.get("content-type") ?? "application/octet-stream",
      "Content-Disposition": response.headers.get("content-disposition") ?? "attachment",
      "Content-Security-Policy": "sandbox; default-src 'none'",
      "X-Content-Type-Options": "nosniff",
      "Cache-Control": "private, no-store",
    },
  });
}
