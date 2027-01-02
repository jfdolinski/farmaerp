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
  // e os de Terminais (/pdv-android e /suri-contador) também: o aparelho que lê o QR Code ainda não tem sessão. O envio de anexo do suporte
  // (/plataforma/suporte/envio) fica de fora porque o proxy guarda o corpo na memória e corta em
  // 10 MB (um vídeo tem até 50 MB); a rota confere o cookie ela mesma e a API confere a sessão.
  // O envio de anexo das tarefas (/tarefas/envio) fica de fora pelo mesmo motivo (vídeo de até 100 MB).
  // A entrada pelo atalho do PDV (/entrar-pelo-pdv) chega sem sessão: é ela que troca o código pela sessão.
  matcher: ["/((?!login|entrar-pelo-pdv|cadastro|app-equipe|pdv-android|suri-contador|api/health|plataforma/suporte/envio/|tarefas/envio/|_next/static|_next/image|favicon.ico).*)"],
};
