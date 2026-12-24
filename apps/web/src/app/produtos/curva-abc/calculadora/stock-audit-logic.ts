// Textos da auditoria do estoque do produto e a conta da média diária e dos dias de estoque da tabela.

export interface StockAuditRow {
  id: string;
  field: string;
  from: string | number | boolean | null;
  to: string | number | boolean | null;
  reason: string;
  branch_name: string;
  occurred_at: string;
  author: string | null;
}

/** Filtro "O que mudou": o faceamento e o financiamento trazem junto as validades. */
export const AUDIT_TYPES: Record<string, string> = {
  curve: "Curva ABC",
  minimum: "Mínimo",
  maximum: "Máximo",
  average: "Média diária",
  facing: "Faceamento",
  financing: "Financiamento",
  lock: "Trava à mão (antiga)",
};

export const FIELD_LABELS: Record<string, string> = {
  curve: "Curva ABC",
  minimum: "Mínimo",
  maximum: "Máximo",
  average: "Média diária",
  facing: "Faceamento",
  facing_until: "Validade do faceamento",
  financing: "Financiamento",
  financing_until: "Validade do financiamento",
  lock: "Trava à mão",
};

const EMPTY: Record<string, string> = { curve: "Sem curva", facing_until: "Sem prazo", financing_until: "Sem prazo" };

/** O valor antes ou depois da mudança, em palavras. */
export function auditValue(field: string, value: StockAuditRow["from"]): string {
  if (value === null) return EMPTY[field] ?? "—";
  if (field === "lock") return value ? "Travado" : "Calculado";
  if (field.endsWith("_until")) return String(value).slice(0, 10).split("-").reverse().join("/");
  return typeof value === "number" ? value.toLocaleString("pt-BR", { maximumFractionDigits: 2 }) : String(value);
}

/** De onde veio a mudança: a rotina, o recálculo pedido por alguém ou a tela. */
export function auditOrigin(row: Pick<StockAuditRow, "reason" | "author">): string {
  if (row.reason === "curve" || row.reason === "routine") return row.author ? "Recalculado na tela" : "Rotina";
  if (row.reason === "save") return "Cálculo gravado na tela";
  if (row.reason === "shelf") return "Digitado na tela";
  return row.reason === "lock" ? "Travado à mão" : "Voltou ao calculado";
}

/**
 * Média de venda por dia: a média limpa da conta do mínimo e máximo ou, na filial que ainda não tem essa conta,
 * a média da curva ABC. As duas são guardadas por mês de 30 dias.
 */
export function dailyAverage(clean: string | null, curve: string | null | undefined): { value: number; fromCurve: boolean } | null {
  if (clean !== null) return { value: Number(clean) / 30, fromCurve: false };
  return curve === null || curve === undefined ? null : { value: Number(curve) / 30, fromCurve: true };
}

/** Quantos dias o estoque de agora dura na média; negativo vale zero; sem venda não há conta. */
export function stockDays(stock: number, daily: number | undefined): number | null {
  if (!daily || daily <= 0) return null;
  return Math.max(0, stock) / daily;
}
