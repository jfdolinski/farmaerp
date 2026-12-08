export const SESSION_COOKIE = "farmaerp_session";

/** Só caminhos internos: evita redirecionar para outro site depois do login. */
export function safeNextPath(value: unknown): string {
  return typeof value === "string" &&
    value.startsWith("/") &&
    !value.startsWith("//") &&
    !value.startsWith("/\\")
    ? value
    : "/terminais";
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
