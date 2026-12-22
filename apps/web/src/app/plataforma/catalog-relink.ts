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

/** Andamento na API: o que roda agora ou o último que terminou. */
export interface RelinkProgress {
  running: boolean;
  startedAt: string;
  finishedAt: string | null;
  total: number;
  failed: string[];
  results: { groupId: string; name: string; unlinked: number; relinked: number; withoutCatalog: number; hasKey: boolean }[];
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

/** Enquanto refaz: quantos clientes já terminaram. */
export function relinkRunningText(progress: RelinkProgress): string {
  const done = progress.results.length + progress.failed.length;
  const where = progress.total > 1 ? ` ${count(done)} de ${count(progress.total)} clientes prontos.` : "";
  return `Refazendo os vínculos.${where} Pode sair desta tela: o trabalho continua.`;
}

/** Clientes que não deram certo; vazio quando todos deram. */
export function relinkFailureText(progress: RelinkProgress): string {
  return progress.failed.length > 0
    ? `Não deu certo em: ${progress.failed.join(", ")}. Nada mudou nesses clientes. Tente de novo.`
    : "";
}

/** Resumo depois de refazer. */
export function relinkSummary(result: Pick<RelinkProgress, "results">): string {
  const total = (key: "unlinked" | "relinked" | "withoutCatalog") => result.results.reduce((sum, row) => sum + row[key], 0);
  const base =
    `${plural(total("unlinked"), "vínculo retirado", "vínculos retirados")}, ` +
    `${plural(total("relinked"), "produto vinculado de novo", "produtos vinculados de novo")}, ` +
    `${plural(total("withoutCatalog"), "produto ficou sem Catálogo", "produtos ficaram sem Catálogo")}.`;
  const withoutKey = result.results.filter((row) => !row.hasKey && row.unlinked > 0).map((row) => row.name);
  return withoutKey.length > 0
    ? `${base} Sem chave do Catálogo, nada foi vinculado de novo em: ${withoutKey.join(", ")}.`
    : base;
}
