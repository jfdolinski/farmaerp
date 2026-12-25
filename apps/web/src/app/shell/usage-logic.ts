// Uso do sistema: qual tela conta, sem nada do registro aberto. Sem React, para os testes.

/** Caminho da tela com o nome do parâmetro no lugar do registro: /vendas/0190... vira /vendas/[id]. */
export function screenPattern(pathname: string, params: Record<string, string | string[] | undefined>): string {
  const names = new Map<string, string>();
  for (const [name, value] of Object.entries(params)) if (typeof value === "string") names.set(value, name);
  const segments = pathname.split("/").filter(Boolean).map((segment) => {
    const name = names.get(segment) ?? names.get(safeDecode(segment));
    return name ? `[${name}]` : segment;
  });
  return `/${segments.join("/")}`;
}

function safeDecode(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

/** Aba montada a partir de um cadastro (cada empresa em Empresas) conta como "registro", sem o identificador. */
export function tabCode(tab: string): string {
  return tab === "" || /^[a-z]+(-[a-z]+)*$/.test(tab) ? tab : "registro";
}

/** As telas da plataforma são do próprio administrador, não dos clientes. */
export function counts(pathname: string): boolean {
  return pathname !== "/plataforma" && !pathname.startsWith("/plataforma/");
}

/** A mesma tela ou aba montada de novo em seguida (a página terminando de carregar) conta uma vez só. */
export function repeated(last: { key: string; at: number } | undefined, key: string, now: number): boolean {
  return last !== undefined && last.key === key && now - last.at < 1000;
}
