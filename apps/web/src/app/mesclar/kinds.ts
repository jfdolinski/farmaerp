/** Tipos de cadastro que podem ser mesclados, na ordem do seletor. */
export const MERGE_KINDS = [
  { value: "department", label: "Departamentos" },
  { value: "category", label: "Categorias" },
  { value: "subcategory", label: "Subcategorias" },
  { value: "manufacturer", label: "Fabricantes próprios" },
  { value: "pricing", label: "Grupos de preço" },
  { value: "price_family", label: "Famílias de preço" },
  { value: "commission", label: "Grupos de comissão" },
  { value: "purchase", label: "Grupos de compra" },
  { value: "customer_group", label: "Grupos de clientes" },
] as const;

export type MergeKind = (typeof MERGE_KINDS)[number]["value"];

export const kindLabel = (kind: string) => MERGE_KINDS.find((k) => k.value === kind)?.label ?? kind;

export interface MergeOption {
  id: string;
  name: string;
  path: string;
  uses: number;
}

export interface MergeCounts {
  kept: string;
  merged: { id: string; name: string }[] | null;
  products: number;
  customers: number;
  rules: number;
  discounts: number;
  children: number;
}

/** Resumo da prévia em frases curtas; só o que muda. */
export function previewLines(counts: MergeCounts): string[] {
  const plural = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;
  return [
    counts.products > 0 && `${plural(counts.products, "produto passa", "produtos passam")} para ${counts.kept}.`,
    counts.customers > 0 && `${plural(counts.customers, "cliente passa", "clientes passam")} para ${counts.kept}.`,
    counts.rules > 0 && `${plural(counts.rules, "regra de preço é copiada", "regras de preço são copiadas")} para ${counts.kept}.`,
    counts.discounts > 0 && `${plural(counts.discounts, "desconto é copiado", "descontos são copiados")} para ${counts.kept}.`,
    counts.children > 0 && `${plural(counts.children, "categoria filha é juntada", "categorias filhas são juntadas")} às de mesmo nome (ou recriadas em ${counts.kept}).`,
  ].filter((line): line is string => typeof line === "string");
}
