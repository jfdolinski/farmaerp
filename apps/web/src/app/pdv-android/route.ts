import { apiDownload } from "@/lib/api";

/** O prazo vale até o fim do arquivo: folga para uma internet lenta baixar o app inteiro. */
const DOWNLOAD_TIMEOUT_MS = 30 * 60_000;

/**
 * Repassa o PDV para Android (APK) ao tablet que leu o QR Code de Terminais. Sem login: o tablet ainda não
 * tem sessão, e o PDV só funciona depois de o terminal ser aprovado na retaguarda.
 */
export async function GET() {
  const response = await apiDownload("/pdv-android", {}, DOWNLOAD_TIMEOUT_MS);
  if (!response.ok) {
    // A API já responde com uma página em português (app ainda não liberado).
    const html = response.headers.get("content-type")?.includes("text/html");
    return new Response(html ? response.body : "Não foi possível baixar o app agora. Tente de novo em instantes.", {
      status: response.status,
      headers: { "Content-Type": html ? "text/html; charset=utf-8" : "text/plain; charset=utf-8", "Cache-Control": "no-store" },
    });
  }
  const size = response.headers.get("content-length");
  return new Response(response.body, {
    headers: {
      "Content-Type": "application/vnd.android.package-archive",
      "Content-Disposition": 'attachment; filename="suri-pdv.apk"',
      "Cache-Control": "no-store",
      ...(size ? { "Content-Length": size } : {}),
    },
  });
}
