import { apiDownload } from "@/lib/api";

/** O prazo vale até o fim do arquivo: folga para uma internet lenta baixar o app inteiro. */
const DOWNLOAD_TIMEOUT_MS = 30 * 60_000;

/**
 * Repassa o Suri Equipe (APK) para o celular que leu o QR Code de "Minha conta". Sem login: o
 * celular ainda não tem sessão, e o app sozinho não entra em conta nenhuma.
 */
export async function GET() {
  const response = await apiDownload("/app-equipe", {}, DOWNLOAD_TIMEOUT_MS);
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
      "Content-Disposition": 'attachment; filename="suri-equipe.apk"',
      "Cache-Control": "no-store",
      ...(size ? { "Content-Length": size } : {}),
    },
  });
}
