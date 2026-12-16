import { apiDownload } from "@/lib/api";

/** O prazo vale até o fim do arquivo: folga para uma internet lenta baixar o instalador inteiro. */
const DOWNLOAD_TIMEOUT_MS = 30 * 60_000;

/** Repassa o instalador do Suri Impressão (servidor de impressão da loja), aos poucos. */
export async function GET() {
  const response = await apiDownload("/suri-impressao", {}, DOWNLOAD_TIMEOUT_MS);
  if (!response.ok) {
    return new Response("Não foi possível baixar o Suri Impressão. Volte a Terminais e tente de novo.", {
      status: response.status,
      headers: { "Content-Type": "text/plain; charset=utf-8" },
    });
  }
  const size = response.headers.get("content-length");
  return new Response(response.body, {
    headers: {
      "Content-Type": "application/octet-stream",
      "Content-Disposition": 'attachment; filename="Suri-Impressao-Setup.exe"',
      "Cache-Control": "no-store",
      ...(size ? { "Content-Length": size } : {}),
    },
  });
}
