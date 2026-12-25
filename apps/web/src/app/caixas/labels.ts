// Textos e contas do fechamento de caixa. Sem React nem imports de tela: servem na tela e nos testes.

const brl = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

/** Os tipos de pagamento, na ordem das colunas e dos cards. */
export const METHODS = [
  { id: "cash", label: "Dinheiro" },
  { id: "credit_card", label: "Crédito" },
  { id: "debit_card", label: "Débito" },
  { id: "pix", label: "PIX" },
  { id: "agreement", label: "Convênio" },
  { id: "store_credit", label: "Crediário" },
  { id: "return_credit", label: "Crédito de devolução" },
  { id: "cashback", label: "Cashback" },
] as const;

/** As formas que o operador conta no fechamento: só entre elas a forma de pagamento pode ser trocada. */
export const DRAWER_METHODS: readonly string[] = ["cash", "credit_card", "debit_card", "pix"];
export const methodLabel = (id: string): string => METHODS.find((method) => method.id === id)?.label ?? id;

/** Os tipos que aparecem: fora só o que está fora do fechamento em todos os caixas da tela. */
export const methodsInside = (sessions: { outside_methods: readonly string[] }[]) =>
  METHODS.filter((method) => sessions.length === 0 || sessions.some((session) => !session.outside_methods.includes(method.id)));

/** Contagem do dinheiro por cédulas e moedas (valor em centavos: quantidade), da maior para a menor. */
export const breakdownText = (breakdown: Record<string, number>): string =>
  Object.entries(breakdown)
    .sort(([x], [y]) => Number(y) - Number(x))
    .map(([cents, quantity]) => `${quantity} × ${brl(Number(cents) / 100)}`)
    .join(" · ");

export type Totals = Partial<Record<string, number>>;

export interface EntryLine {
  source: "sale" | "credit" | "delivery" | null;
  payment_id: string | null;
  method: string;
  amount: number;
  form_id: string | null;
  form_name: string | null;
  card_brand: string | null;
}

export interface Entry {
  id: string;
  kind: string;
  moved_at: string;
  total: number;
  lines: EntryLine[];
  sale_id: string | null;
  return_id: string | null;
  code: string | null;
  sale_total: number | null;
  canceled: boolean;
  /** A receber na entrega: entra no caixa que fizer a baixa. */
  on_delivery: number | null;
  return_total: number | null;
  return_destination: string | null;
  return_paid: boolean;
  reason: string | null;
  customer_name: string | null;
  person_name: string | null;
  released_by_name: string | null;
}

export interface HistoryEvent {
  id: string;
  kind: string;
  at: string;
  user_name: string;
  reason: string | null;
  detail: Record<string, unknown>;
}

/** Diferença do fechamento: sobra (+) ou falta (−). */
export function differenceText(value: string | number | null): string {
  if (value === null) return "—";
  const number = Number(value);
  if (number === 0) return "Sem diferença";
  return number > 0 ? `Sobra de ${brl(number)}` : `Falta de ${brl(-number)}`;
}

export type Situation = "open" | "review" | "closed";
export const SITUATION_TEXT: Record<Situation, string> = { open: "Aberto", review: "Em conferência", closed: "Fechado" };
export const situationOf = (session: { status: "open" | "closed"; reviewed_at: string | null }): Situation =>
  session.status === "open" ? "open" : session.reviewed_at === null ? "review" : "closed";

const KINDS: Record<string, string> = {
  opening: "Fundo de troco",
  sale: "Venda",
  canceled_sale: "Venda cancelada",
  credit: "Recebimento do crediário",
  delivery: "Baixa de entrega",
  delivery_change: "Troco para o entregador",
  withdrawal: "Sangria",
  supply: "Suprimento",
  return: "Devolução",
  return_document: "Devolução",
  cancel_refund: "Devolução de venda cancelada",
  adjustment: "Mudança depois do fechamento",
};
export const kindText = (kind: string): string => KINDS[kind] ?? kind;

/** Devolução ao cliente: a linha fica em vermelho. */
export const isReturn = (entry: Pick<Entry, "kind">): boolean => ["return", "return_document", "cancel_refund"].includes(entry.kind);

/** Quanto o movimento somou numa forma; sem nada nela, null. */
export function amountIn(entry: Pick<Entry, "lines">, method: string): number | null {
  const lines = entry.lines.filter((line) => line.method === method);
  return lines.length === 0 ? null : Math.round(lines.reduce((sum, line) => sum + line.amount, 0) * 100) / 100;
}

/** Nome da forma na linha: a cadastrada, com a bandeira quando ela não está no nome. */
export function lineText(line: EntryLine): string {
  const name = line.form_name ?? methodLabel(line.method);
  return line.card_brand && !name.toUpperCase().includes(line.card_brand.toUpperCase()) ? `${name} ${line.card_brand}` : name;
}

/** O que mais a pessoa precisa saber do movimento: motivo, o que falta receber ou pagar. */
export function noteText(entry: Entry): string {
  const parts: string[] = [];
  if (entry.on_delivery) parts.push(`${brl(entry.on_delivery)} a receber na entrega`);
  if (entry.kind === "return_document" && entry.return_destination === "cash") {
    parts.push(entry.return_paid ? `${brl(entry.return_total ?? 0)} pagos em outro caixa` : `${brl(entry.return_total ?? 0)} ainda não pagos ao cliente`);
  }
  if (entry.kind === "sale" && entry.canceled) parts.push("cancelada depois do fechamento");
  if (entry.reason && entry.kind !== "sale") parts.push(entry.reason);
  if (entry.released_by_name) parts.push(`liberada por ${entry.released_by_name}`);
  if (entry.kind === "adjustment") parts.push("o que mudou por fora depois que o operador fechou");
  return parts.join(" · ");
}

export const sumTotals = (totals: Totals): number => Math.round(Object.values(totals).reduce<number>((sum, value) => sum + (value ?? 0), 0) * 100) / 100;

/** Valor digitado (1.234,56 ou 1234.56), em reais; null quando não é um valor. */
export function parseMoney(raw: string): number | null {
  const text = raw.trim();
  const plain = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,10}(\.\d{1,2})?$/.test(plain) ? Number(plain) : null;
}

export function historyText(event: HistoryEvent): string {
  if (event.kind === "reviewed") return "Conferência concluída";
  if (event.kind === "reopened") return "Conferência reaberta";
  if (event.kind === "payment_changed") {
    const detail = event.detail as { from: string; to: string; amount: number; from_form: string | null; to_form: string | null; reference: string | null; source: string };
    const where = detail.source === "credit" ? " (recebimento do crediário)" : detail.reference ? ` (${detail.source === "delivery" ? "entrega da venda" : "venda"} ${detail.reference})` : "";
    return `${brl(detail.amount)} de ${detail.from_form ?? methodLabel(detail.from)} para ${detail.to_form ?? methodLabel(detail.to)}${where}`;
  }
  if (event.kind === "count_changed") {
    const changes = event.detail as Record<string, { from: number; to: number }>;
    const parts = METHODS.filter((method) => changes[method.id]).map((method) => `${method.label} de ${brl(changes[method.id].from)} para ${brl(changes[method.id].to)}`);
    return `Valor informado: ${parts.join("; ")}`;
  }
  return event.kind;
}
