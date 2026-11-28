import { apiDownload } from "@/lib/api";

/** PDF do pedido de carta de correção ao fornecedor, repassado da API com a sessão de quem pediu. */
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  const response = await apiDownload(`/admin/purchase-invoices/${encodeURIComponent(id)}/correction/pdf`);
  if (!response.ok) {
    return new Response("Não foi possível gerar o pedido. Volte à nota e tente de novo.", {
      status: response.status,
      headers: { "Content-Type": "text/plain; charset=utf-8" },
    });
  }
  return new Response(await response.arrayBuffer(), {
    headers: {
      "Content-Type": "application/pdf",
      "Content-Disposition": response.headers.get("content-disposition") ?? 'attachment; filename="Pedido-carta-de-correcao.pdf"',
    },
  });
}
