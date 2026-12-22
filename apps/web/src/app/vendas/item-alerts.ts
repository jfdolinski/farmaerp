/** O que a tela precisa da venda para achar os itens com problema. */
export interface ItemAlertSource {
  items: { line: number; product_code: number }[];
  alerts: { kind: string; line: number | null; detail: Record<string, unknown> }[];
  /** Itens sem tributação para a nota, como está na central agora (só enquanto a nota não saiu). */
  tax_problems?: { line: number; message: string | null }[];
  nfce?: unknown;
  situation: string;
  nfce_pending: { detail: string | null; at: string } | null;
  nfce_resend: { last: { status: string; result_detail: string | null; finished_at: string | null } | null } | null;
}

export interface ItemAlerts {
  /** Deixam o item em vermelho. */
  problems: string[];
  /** O caixa recusou, mas a central já está certa: falta só reenviar. */
  fixed: boolean;
}

/** O último motivo que o caixa mandou: o do pedido de reenvio, quando é mais novo que o da venda. */
function lastDetail(sale: ItemAlertSource): string | null {
  const last = sale.nfce_resend?.last;
  const pending = sale.nfce_pending;
  if (last?.status === "failed" && (!pending || new Date(last.finished_at ?? 0) >= new Date(pending.at))) return last.result_detail;
  return pending?.detail ?? null;
}

/**
 * Alertas de cada item, pela linha. O caixa para no primeiro produto com problema, então a falta de
 * tributação vem da central, que confere todos de uma vez.
 */
export function itemAlerts(sale: ItemAlertSource, alertText: (kind: string, detail: Record<string, unknown>) => string): Map<number, ItemAlerts> {
  const result = new Map<number, ItemAlerts>();
  const entry = (line: number) => {
    const found = result.get(line) ?? { problems: [], fixed: false };
    result.set(line, found);
    return found;
  };
  for (const alert of sale.alerts) {
    if (alert.line !== null) entry(alert.line).problems.push(alertText(alert.kind, alert.detail ?? {}));
  }
  if (sale.nfce || sale.situation === "canceled") return result;

  const missing = new Set<number>();
  for (const problem of sale.tax_problems ?? []) {
    missing.add(problem.line);
    entry(problem.line).problems.push(`Sem tributação para a nota.${problem.message ? ` ${problem.message}` : ""}`);
  }
  // Textos do caixa (nfce_emitter.dart e nfce.dart): "Produto 10 sem tributação." e "... (item 10)."
  const detail = lastDetail(sale) ?? "";
  const absent = /^Produto (\d+) sem (?:tributação|NCM)/.exec(detail);
  const refused = /\(item (\d+)\)/.exec(detail);
  const code = absent?.[1] ?? refused?.[1];
  for (const item of sale.items) {
    if (code === undefined || String(item.product_code) !== code || missing.has(item.line)) continue;
    if (absent) entry(item.line).fixed = true;
    else entry(item.line).problems.push(`O caixa não montou a nota: ${detail}`);
  }
  return result;
}
