import { NextRequest, NextResponse } from "next/server";
import { SESSION_COOKIE } from "@/lib/session-cookie";

/**
 * Primeira barreira: sem cookie, nem renderiza a página.
 * Se a sessão é válida, quem decide é a API, a cada requisição.
 */
export function proxy(request: NextRequest) {
  if (request.cookies.has(SESSION_COOKIE)) {
    return NextResponse.next();
  }
  const login = new URL("/login", request.url);
  login.searchParams.set("next", request.nextUrl.pathname);
  return NextResponse.redirect(login);
}

export const config = {
  // O cadastro (/cadastro) é aberto, como a tela de entrada. O download do Suri Equipe (/app-equipe)
  // também: o celular que lê o QR Code ainda não tem sessão.
  matcher: ["/((?!login|cadastro|app-equipe|api/health|_next/static|_next/image|favicon.ico).*)"],
};
