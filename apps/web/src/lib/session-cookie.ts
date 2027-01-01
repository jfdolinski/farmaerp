export const SESSION_COOKIE = "farmaerp_session";

/** Esta entrada ainda precisa mostrar o aviso das despesas obrigatórias (apagado ao fechar o aviso). */
export const ONBOARDING_COOKIE = "suri_onboarding_notice";

/** Idem, para o aviso dos descontos que estão terminando. */
export const ENDING_DISCOUNTS_COOKIE = "suri_ending_discounts_notice";

/**
 * Só caminhos internos: evita redirecionar para outro site depois do login. O navegador ignora
 * tabulação e quebra de linha e trata "\\" como "/", então "/<tab>/outro.site" viraria
 * "//outro.site": esses caracteres são recusados e o caminho é conferido como o navegador o lê.
 */
export function isInternalPath(value: unknown): value is string {
  if (typeof value !== "string" || !value.startsWith("/") || /[\u0000-\u001f\u007f\\]/.test(value) || value.startsWith("//")) return false;
  try {
    return new URL(value, "http://interno.invalid").origin === "http://interno.invalid";
  } catch {
    return false;
  }
}

export function safeNextPath(value: unknown): string {
  return isInternalPath(value) ? value : "/terminais";
}

/** Como o cookie da sessão é gravado: fora do alcance de scripts e, em produção, só por HTTPS. */
export function sessionCookieOptions(env: Record<string, string | undefined> = process.env) {
  return {
    httpOnly: true,
    secure: env.NODE_ENV === "production" && env.APP_ENV !== "development",
    sameSite: "lax" as const,
    path: "/",
    maxAge: 12 * 60 * 60,
  };
}

/** Código do atalho do PDV como a API gera (256 bits em base64url). Qualquer outra coisa nem é enviada. */
export function pdvAccessCode(fragment: unknown): string | null {
  const value = typeof fragment === "string" ? fragment.replace(/^#/, "") : "";
  return /^[A-Za-z0-9_-]{43}$/.test(value) ? value : null;
}
