import type { DecimalPlaces } from "../shell/decimal-field";

export type IndicatorId = "revenue" | "sales" | "avg_ticket" | "items_per_sale" | "single_item_pct" | "margin_pct" | "discount_pct";

export interface Indicator {
  id: IndicatorId;
  label: string;
  about: string;
  prefix?: string;
  suffix?: string;
  places: DecimalPlaces;
}

const TWO: DecimalPlaces = { min: 2, max: 2 };

/** Os indicadores com meta, na ordem da tela. */
export const INDICATORS: Indicator[] = [
  { id: "revenue", label: "Faturamento", about: "Valor vendido no mês.", prefix: "R$ ", places: TWO },
  { id: "sales", label: "Número de vendas", about: "Quantidade de vendas no mês.", places: { min: 0, max: 0 } },
  { id: "avg_ticket", label: "Ticket médio", about: "Faturamento dividido pelo número de vendas.", prefix: "R$ ", places: TWO },
  { id: "items_per_sale", label: "Itens por venda", about: "Unidades divididas pelo número de vendas.", places: TWO },
  { id: "single_item_pct", label: "Vendas com um item", about: "% das vendas com um produto só. Quanto menor, melhor: use percentual negativo.", suffix: "%", places: TWO },
  { id: "margin_pct", label: "Margem", about: "% de margem sobre o custo conhecido.", suffix: "%", places: TWO },
  { id: "discount_pct", label: "Desconto", about: "% de desconto sobre o preço. Quanto menor, melhor: use percentual negativo.", suffix: "%", places: TWO },
];

/** Percentual de crescimento: com sinal, até 2 casas. */
export const GROWTH: DecimalPlaces = { min: 0, max: 2, signed: true };

export interface GoalCell {
  base: number | null;
  percent: number | null;
  suggested: number | null;
  amount: number | null;
  automatic: boolean;
  removed: boolean;
}

export interface GoalRow {
  branch_id: string;
  branch_name: string;
  seller_id: string | null;
  seller_name: string | null;
  goals: Partial<Record<IndicatorId, GoalCell>>;
}

export type Percents = Partial<Record<IndicatorId, number>>;

export interface GoalSheet {
  month: string;
  base: "previous_month" | "last_year" | "average_3_months";
  base_from: string;
  base_to: string;
  base_closed: boolean;
  can_generate: boolean;
  can_network: boolean;
  branches: { branch_id: string; name: string; can_cost: boolean }[];
  growth: { network: Percents; branches: Record<string, Percents> };
  rows: GoalRow[];
}

/** O número do campo: null quando vazio, NaN quando não serve (texto, casas demais). */
export function readNumber(raw: string, places: DecimalPlaces): number | null {
  const text = raw.trim();
  if (text === "") return null;
  const match = /^(-?)(\d{1,3}(?:\.\d{3})+|\d+)(?:,(\d+))?$/.exec(text) ?? (text.includes(",") ? null : /^(-?)(\d+)(?:\.(\d+))?$/.exec(text));
  if (!match || (match[1] && !places.signed) || (match[3]?.length ?? 0) > places.max) return Number.NaN;
  return Number(`${match[1]}${match[2].replaceAll(".", "")}${match[3] ? `.${match[3]}` : ""}`);
}

/** Texto do valor dentro do campo (sem milhar, como os outros campos com decimal). */
export function fieldText(value: number | null | undefined, places: DecimalPlaces): string {
  if (value === null || value === undefined) return "";
  return value.toLocaleString("pt-BR", { minimumFractionDigits: places.min, maximumFractionDigits: places.max, useGrouping: false });
}

/** Valor com a unidade, para ler. */
export function showValue(indicator: Indicator, value: number): string {
  // A base do número de vendas é proporcional aos dias e pode vir quebrada: mostra inteira.
  const text = value.toLocaleString("pt-BR", { minimumFractionDigits: indicator.places.min, maximumFractionDigits: indicator.places.max });
  return `${indicator.prefix ?? ""}${text}${indicator.suffix ?? ""}`;
}

export const showGrowth = (percent: number) => `${percent > 0 ? "+" : ""}${percent.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`;

export type Edit = { text: string } | { automatic: true };
export const cellKey = (row: { branch_id: string; seller_id: string | null }, indicator: IndicatorId) => `${row.branch_id}/${row.seller_id ?? ""}/${indicator}`;

export interface GoalChange {
  branchId: string;
  sellerId: string | null;
  indicator: IndicatorId;
  amount?: number | null;
  automatic?: true;
}

/** Só o que mudou de verdade, e as células com valor que não serve (nada é enviado enquanto houver). */
export function goalChanges(rows: GoalRow[], edits: Record<string, Edit>): { changes: GoalChange[]; invalid: string[] } {
  const changes: GoalChange[] = [];
  const invalid: string[] = [];
  for (const row of rows) {
    for (const indicator of INDICATORS) {
      const key = cellKey(row, indicator.id);
      const edit = edits[key];
      if (!edit) continue;
      const where = { branchId: row.branch_id, sellerId: row.seller_id, indicator: indicator.id };
      if ("automatic" in edit) {
        changes.push({ ...where, automatic: true });
        continue;
      }
      const amount = readNumber(edit.text, indicator.places);
      if (amount !== null && (Number.isNaN(amount) || amount <= 0 || amount > (indicator.suffix === "%" ? 100 : 999_999_999.99))) invalid.push(key);
      else if (amount !== (row.goals[indicator.id]?.amount ?? null)) changes.push({ ...where, amount });
    }
  }
  return { changes, invalid };
}

export interface GrowthChange {
  base?: string;
  network?: Record<string, number | null>;
  branches?: Record<string, Record<string, number | null>>;
}

/** O que mudou no crescimento. Campos: "rede/indicador" e "filial/indicador"; vazio tira o percentual. */
export function growthChanges(sheet: Pick<GoalSheet, "base" | "growth">, base: string, fields: Record<string, string>): { change: GrowthChange; invalid: string[] } {
  const change: GrowthChange = {};
  const invalid: string[] = [];
  if (base !== sheet.base) change.base = base;
  for (const [key, text] of Object.entries(fields)) {
    const [scope, id] = key.split("/") as [string, IndicatorId];
    const percent = readNumber(text, GROWTH);
    if (percent !== null && (Number.isNaN(percent) || percent <= -100 || percent > 500)) {
      invalid.push(key);
      continue;
    }
    const current = (scope === "rede" ? sheet.growth.network : sheet.growth.branches[scope])?.[id] ?? null;
    if (percent === current) continue;
    if (scope === "rede") change.network = { ...change.network, [id]: percent };
    else change.branches = { ...change.branches, [scope]: { ...change.branches?.[scope], [id]: percent } };
  }
  return { change, invalid };
}
