// Textos e contas da contagem por amostra.

export interface Reason {
  code: string;
  detail: string | null;
}

export interface Rules {
  subcategories: { categoryId: string; quantity: number; categoryName?: string | null }[];
  noSale: { days: number; quantity: number } | null;
  canceledSales: boolean;
  returns: boolean;
  releasedInvoices: boolean;
  periodDays: number;
}

export const STATUS_LABELS: Record<string, string> = {
  open: "Contando",
  counted: "Aguardando conferência",
  closed: "Conferida",
};

export const FREQUENCY_LABELS: Record<string, string> = {
  once: "Uma vez",
  daily: "Todo dia",
  weekly: "Toda semana",
  monthly: "Todo mês",
};

/** Por que o produto entrou na contagem, em uma frase. */
export function reasonText(reason: Reason): string {
  const detail = reason.detail?.trim();
  switch (reason.code) {
    case "subcategory":
      return detail ? `Sorteado na categoria ${detail}` : "Sorteado na categoria";
    case "no_sale":
      return detail ? `Sem venda desde ${detail}` : "Tem saldo e nunca vendeu nesta filial";
    case "canceled_sale":
      return detail ? `Venda cancelada ${detail}` : "Venda cancelada";
    case "return":
      return detail ? `Devolução ${detail}` : "Devolução";
    case "released_invoice":
      return detail ? `Nota de compra ${detail} liberada pelo supervisor` : "Nota de compra liberada pelo supervisor";
    default:
      return reason.code;
  }
}

/** As regras do agendamento, resumidas para a lista. */
export function rulesText(rules: Rules): string {
  const parts: string[] = [];
  for (const rule of rules.subcategories ?? []) parts.push(`${rule.quantity} de ${rule.categoryName ?? "categoria"}`);
  if (rules.noSale) parts.push(`${rules.noSale.quantity} sem venda há ${rules.noSale.days} dias`);
  const recent: string[] = [];
  if (rules.canceledSales) recent.push("vendas canceladas");
  if (rules.returns) recent.push("devoluções");
  if (rules.releasedInvoices) recent.push("notas liberadas pelo supervisor");
  if (recent.length > 0) parts.push(`${recent.join(", ")} dos últimos ${rules.periodDays} dias`);
  return parts.join(" · ");
}

/** Acuracidade: itens que bateram sobre os contados. Sem contagem, não há número. */
export function accuracyText(matched: number, counted: number): string {
  if (!counted) return "—";
  return `${((matched / counted) * 100).toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%`;
}

export function quantityText(value: number | null | undefined): string {
  return value === null || value === undefined ? "—" : value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });
}

/** Diferença com sinal: sobra (+) ou falta (−). */
export function differenceText(value: number | null | undefined): string {
  if (value === null || value === undefined) return "—";
  if (value === 0) return "0";
  return `${value > 0 ? "+" : "−"}${Math.abs(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 })}`;
}

/** "2026-12-06" → "06/12/2026". */
export function dayText(value: string | null | undefined): string {
  if (!value) return "—";
  const [year, month, day] = value.slice(0, 10).split("-");
  return `${day}/${month}/${year}`;
}

/** Lê as regras do formulário do agendamento. */
export function rulesFromForm(get: (field: string) => string, categoryIds: string[]): Record<string, unknown> {
  const whole = (field: string) => {
    const raw = get(field);
    return raw === "" ? null : Number(raw);
  };
  const subcategories = categoryIds
    .map((categoryId, index) => ({ categoryId, quantity: whole(`categoryQuantity${index}`) }))
    .filter((rule) => rule.categoryId !== "");
  const noSaleDays = whole("noSaleDays");
  return {
    subcategories,
    noSale: get("noSale") === "on" ? { days: noSaleDays, quantity: whole("noSaleQuantity") } : null,
    canceledSales: get("canceledSales") === "on",
    returns: get("returns") === "on",
    releasedInvoices: get("releasedInvoices") === "on",
    periodDays: whole("periodDays") ?? 7,
  };
}
