import { apiDownload } from "@/lib/api";

/** O prazo vale até o fim do arquivo: folga para uma internet lenta baixar um mês inteiro de notas. */
const DOWNLOAD_TIMEOUT_MS = 30 * 60_000;

/** Repassa uma parte do arquivo de exportação de XML, aos poucos, com a sessão de quem pediu. */
export async function GET(_request: Request, { params }: { params: Promise<{ id: string; part: string }> }) {
  const { id, part } = await params;
  const response = await apiDownload(`/admin/fiscal/xml-exports/${encodeURIComponent(id)}/parts/${encodeURIComponent(part)}`, {}, DOWNLOAD_TIMEOUT_MS);
  if (!response.ok) {
    const gone = response.status === 410;
    return new Response(
      gone
        ? "O arquivo desta exportação não está mais disponível. Volte a Exportar XML e peça de novo."
        : "Não foi possível baixar o arquivo. Volte a Exportar XML e tente de novo.",
      { status: response.status, headers: { "Content-Type": "text/plain; charset=utf-8" } },
    );
  }
  const size = response.headers.get("content-length");
  return new Response(response.body, {
    headers: {
      "Content-Type": "application/zip",
      "Content-Disposition": response.headers.get("content-disposition") ?? 'attachment; filename="xml.zip"',
      "X-Content-Type-Options": "nosniff",
      "Cache-Control": "private, no-store",
      ...(size ? { "Content-Length": size } : {}),
    },
  });
}
