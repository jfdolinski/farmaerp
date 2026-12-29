// Textos e conferências dos cupons de desconto, usados pela página do servidor e pelo formulário.

export interface CouponRow {
  id: string;
  name: string;
  origin: "period" | "partner" | "code";
  discount_kind: "amount" | "percent";
  discount_value: number;
  min_total: number;
  valid_from: string;
  valid_to: string | null;
  period_total: number | null;
  period_days: number | null;
  validity_days: number | null;
  code: string | null;
  partner_name: string | null;
  commission_percent: number | null;
  once_per_customer: boolean;
  status: string;
  branches: string[];
  departments: string[];
  issued: number;
  redeemed: number;
  uses: number;
  discount: number;
  revenue: number;
  /** Vazio sem permissão de ver custos ou sem custo nos produtos. */
  profit: number | null;
  commission: number;
}

export interface CouponList {
  can_cost: boolean;
  rows: CouponRow[];
}

export const ORIGINS: { code: CouponRow["origin"]; label: string; hint: string }[] = [
  { code: "period", label: "Compras por período", hint: "O cliente identificado ganha quando a soma das compras chega ao valor. O cupom sai impresso no fim da venda e a soma recomeça." },
  { code: "partner", label: "Divulgador", hint: "Um código para o parceiro divulgar. A apuração mostra as vendas que ele trouxe e a comissão." },
  { code: "code", label: "Código livre", hint: "Um código que qualquer cliente pode dizer no caixa, sem divulgador." },
];

/** Símbolo junto do texto: a situação não depende da cor. */
export const COUPON_STATUS: Record<string, string> = {
  active: "✓ Ativo",
  scheduled: "◷ Agendado",
  paused: "‖ Pausado",
  expired: "✕ Vencido",
  ended: "■ Encerrado",
};

/** Letras que cabem numa linha da letra grande da impressora de 42 colunas. */
export const COUPON_NAME_MAX = 19;

export const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const plain = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 4 });
export const dayText = (day: string) => day.split("-").reverse().join("/");

export const couponValue = (kind: string, value: number) => (kind === "percent" ? `${plain(value)}%` : money(value));

/** Como o cliente recebe, numa frase. */
export function couponRule(row: CouponRow): string {
  if (row.origin === "period") return `${money(row.period_total ?? 0)} em compras em ${row.period_days} ${row.period_days === 1 ? "dia" : "dias"}`;
  const once = row.once_per_customer ? ", um uso por cliente" : "";
  if (row.origin === "partner") return `${row.partner_name}, código ${row.code}${once}`;
  return `Código ${row.code}${once}`;
}

/** Até quando vale: a campanha e, no cupom impresso, o prazo do papel. */
export function couponPeriod(row: CouponRow): string {
  const campaign = row.valid_to ? `${dayText(row.valid_from)} a ${dayText(row.valid_to)}` : `Desde ${dayText(row.valid_from)}`;
  return row.validity_days ? `${campaign}; o papel vale ${row.validity_days} ${row.validity_days === 1 ? "dia" : "dias"}` : campaign;
}

/** Quanto dos cupons entregues no período já foi usado. */
export const redeemedText = (row: CouponRow) =>
  row.origin === "period" && row.issued > 0 ? `${row.redeemed} (${Math.round((row.redeemed * 100) / row.issued)}%)` : "—";

/** Dias do período da apuração: os do endereço quando valem, senão os últimos 30 dias. */
export function reportPeriod(from: string, to: string, now: Date): { from: string; to: string } {
  const day = /^\d{4}-\d{2}-\d{2}$/;
  const brasilia = (date: Date) => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(date);
  const span = day.test(from) && day.test(to) ? (Date.parse(to) - Date.parse(from)) / 86_400_000 : Number.NaN;
  if (span >= 0 && span <= 366) return { from, to };
  return { from: brasilia(new Date(now.getTime() - 29 * 86_400_000)), to: brasilia(now) };
}

export interface CouponDraft {
  origin: string;
  name: string;
  kind: string;
  value: number | null;
  minTotal: number | null;
  validFrom: string;
  validTo: string;
  periodTotal: number | null;
  periodDays: number | null;
  validityDays: number | null;
  code: string;
  partnerName: string;
  commission: number | null;
}

const days = (value: number | null) => value !== null && Number.isInteger(value) && value >= 1 && value <= 365;

/** O que falta ou está errado no cupom novo; vazio quando está pronto. O banco confere de novo. */
export function couponProblem(draft: CouponDraft): string | null {
  const name = draft.name.trim();
  if (!name) return "Informe o nome do cupom.";
  if (name.length > COUPON_NAME_MAX) return `O nome do cupom tem até ${COUPON_NAME_MAX} letras, para sair grande no papel.`;
  if (draft.value === null || draft.value <= 0) return "Informe o valor do desconto.";
  if (draft.kind === "percent" && draft.value >= 100) return "O percentual precisa ser menor que 100.";
  if (draft.kind === "amount" && (draft.minTotal ?? 0) <= draft.value) return "A compra mínima precisa ser maior que o valor do cupom.";
  if (!draft.validFrom) return "Informe o início.";
  if (draft.validTo && draft.validTo < draft.validFrom) return "O fim não pode ser antes do início.";
  if (draft.origin === "period") {
    if (draft.periodTotal === null || draft.periodTotal <= 0) return "Informe quanto o cliente precisa somar em compras.";
    if (!days(draft.periodDays)) return "O período das compras vai de 1 a 365 dias.";
    if (!days(draft.validityDays)) return "A validade do papel vai de 1 a 365 dias.";
    return null;
  }
  const code = draft.code.trim();
  if (!/^[A-Za-z0-9]{3,20}$/.test(code)) return "O código tem de 3 a 20 letras ou números, sem espaço nem acento.";
  if (/^K\d{10}$/i.test(code)) return "Este formato de código é dos cupons impressos. Use outro.";
  if (draft.origin === "partner") {
    if (!draft.partnerName.trim()) return "Informe o divulgador.";
    if (draft.commission === null || draft.commission < 0 || draft.commission > 100) return "Informe a comissão, de 0 a 100%.";
  }
  return null;
}
