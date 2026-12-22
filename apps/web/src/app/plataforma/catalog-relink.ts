// Refazer vínculos com o Catálogo, na Plataforma: textos da confirmação e do resultado. A tela fica em
// catalog-sync.tsx.

export interface RelinkGroup {
  group_id: string;
  name: string;
  products: number;
  linked: number;
}

export interface RelinkRun {
  id: string;
  group_name: string;
  user_name: string | null;
  unlinked: number;
  relinked: number;
  without_catalog: number;
  occurred_at: string;
}

export interface RelinkResult {
  results: { groupId: string; name: string; unlinked: number; relinked: number; withoutCatalog: number; hasKey: boolean }[];
  unlinked: number;
  relinked: number;
  withoutCatalog: number;
}

/** Valor do seletor para todos os clientes. */
export const ALL_GROUPS = "all";

const count = (value: number) => value.toLocaleString("pt-BR");
const plural = (value: number, one: string, many: string) => `${count(value)} ${value === 1 ? one : many}`;

/** Pergunta antes de refazer: o que acontece com os vínculos e com os produtos que não voltarem. */
export function relinkConfirmText(groupId: string, groups: RelinkGroup[]): string {
  const chosen = groups.find((group) => group.group_id === groupId);
  const who = groupId === ALL_GROUPS ? `todos os clientes (${plural(groups.length, "cliente", "clientes")})` : `o cliente ${chosen?.name ?? ""}`;
  const linked = groupId === ALL_GROUPS ? groups.reduce((sum, group) => sum + group.linked, 0) : (chosen?.linked ?? 0);
  return [
    `Refazer os vínculos com o Catálogo de ${who}?`,
    "",
    `Todos os vínculos são retirados (hoje ${plural(linked, "produto vinculado", "produtos vinculados")}), inclusive os feitos à mão e os com dados próprios. ` +
      "Depois, cada produto é vinculado de novo pelo código de barras principal.",
    "Os produtos que não voltarem a vincular ficam sem tributação e não podem ser vendidos até alguém vincular à mão.",
    "",
    "Isto não pode ser desfeito.",
  ].join("\n");
}

/** Resumo depois de refazer. */
export function relinkSummary(result: RelinkResult): string {
  const base =
    `${plural(result.unlinked, "vínculo retirado", "vínculos retirados")}, ` +
    `${plural(result.relinked, "produto vinculado de novo", "produtos vinculados de novo")}, ` +
    `${plural(result.withoutCatalog, "produto ficou sem Catálogo", "produtos ficaram sem Catálogo")}.`;
  const withoutKey = result.results.filter((row) => !row.hasKey && row.unlinked > 0).map((row) => row.name);
  return withoutKey.length > 0
    ? `${base} Sem chave do Catálogo, nada foi vinculado de novo em: ${withoutKey.join(", ")}.`
    : base;
}
