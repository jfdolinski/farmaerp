// Textos da aba Condições do produto: tudo o que vale, ou já valeu, para ele.

export interface ConditionRow {
  source: "discount" | "coupon" | "rule";
  id: string;
  name: string;
  level: string;
  target_name: string | null;
  /** Vazio: todas as filiais. */
  branches: string[];
  starts_at: string;
  ends_at: string | null;
  ended_at: string | null;
  ended_by: string | null;
  reason: string | null;
  status: string;
  /** weight: não vale para produto por peso. overridden: outra regra mais específica vale no lugar. */
  note: "weight" | "overridden" | null;
  /** Campos próprios de cada origem. */
  data: Record<string, unknown>;
}

export interface ProductConditions {
  page: number;
  page_size: number;
  total: number;
  counts: Record<string, number>;
  /** Falso: a pessoa não vê os descontos da rede inteira, só os das filiais dela. */
  network: boolean;
  rows: ConditionRow[];
}

/** Situações do filtro, na ordem da tela. A primeira é a que abre. */
export const CONDITION_FILTERS: { value: string; status: string; label: string }[] = [
  { value: "", status: "active", label: "Em vigor" },
  { value: "agendadas", status: "scheduled", label: "Agendadas" },
  { value: "pausadas", status: "paused", label: "Pausadas" },
  { value: "vencidas", status: "expired", label: "Vencidas" },
  { value: "canceladas", status: "ended", label: "Canceladas" },
  { value: "todas", status: "all", label: "Todas" },
];

/** Filtro do endereço (?situacao=); o que não existe abre em vigor. */
export const conditionFilter = (value: unknown) =>
  CONDITION_FILTERS.find((filter) => filter.value === value) ?? CONDITION_FILTERS[0];

/** Símbolo junto do texto: a situação não depende da cor. */
export const CONDITION_STATUS: Record<string, string> = {
  active: "✓ Em vigor",
  scheduled: "◷ Agendada",
  paused: "‖ Pausada",
  expired: "✕ Vencida",
  ended: "■ Cancelada",
};

export const SOURCE_LABELS: Record<ConditionRow["source"], string> = {
  discount: "Desconto",
  coupon: "Cupom",
  rule: "Regra",
};

export const NOTES: Record<"weight" | "overridden", string> = {
  weight: "Não vale no caixa: este produto é vendido por peso.",
  overridden: "Não está sendo usada: uma regra mais específica vale no lugar dela.",
};

/** Quantas há em cada filtro. */
export function conditionCount(counts: Record<string, number>, status: string): number {
  return status === "all" ? Object.values(counts).reduce((sum, count) => sum + count, 0) : (counts[status] ?? 0);
}

const day = (moment: number) => new Date(moment).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

/** Período com o último dia em que vale (o fim gravado é a meia-noite seguinte). */
export const periodText = (row: Pick<ConditionRow, "starts_at" | "ends_at">) =>
  row.ends_at === null
    ? `Desde ${day(Date.parse(row.starts_at))}, sem data final`
    : `${day(Date.parse(row.starts_at))} até ${day(Date.parse(row.ends_at) - 1)}`;

/** Quem cancelou e quando; vazio se não foi cancelada. */
export const endedText = (row: Pick<ConditionRow, "ended_at" | "ended_by">) =>
  row.ended_at ? `Cancelada em ${day(Date.parse(row.ended_at))}${row.ended_by ? ` por ${row.ended_by}` : ""}` : null;

/** O que a regra significa, em uma frase. */
export function ruleText(kind: string, value: number): string {
  const percent = `${value.toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`;
  switch (kind) {
    case "max_discount":
      return `Desconto manual de até ${percent}`;
    case "commission":
      return `${percent} de comissão para o vendedor`;
    case "cashback":
      return `${percent} de cashback para o cliente`;
    case "cost_tolerance":
      return `Custo da nota pode variar até ${percent}`;
    default:
      return percent;
  }
}
