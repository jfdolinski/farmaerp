// Textos e contas das despesas (usados na página, nos formulários e nos testes).

export interface ExpenseTitle {
  id: string;
  line: number;
  number: string | null;
  /** Linha digitável do boleto. */
  barcode?: string | null;
  due_date: string;
  amount: number;
  /** Desconto, acréscimo e taxa de boleto: a pagar = valor − desconto + acréscimo + taxa. */
  discount: number;
  surcharge: number;
  bank_fee: number;
  amount_due: number;
  paid: number;
  status: "open" | "partial" | "paid";
  paid_at: string | null;
  overdue: boolean;
}

export interface ExpenseAllocation {
  branch_id: string;
  branch_name: string;
  percent: number;
  amount: number;
}

export type TaxKind = "pis" | "cofins" | "icms" | "ibs" | "cbs" | "iss" | "irrf" | "inss" | "csrf";

export interface ExpenseTax {
  kind: TaxKind;
  base: number | null;
  rate: number | null;
  amount: number;
  creditable: boolean;
  /** Digitado (manual) ou lido do XML da nota (xml). */
  source: "manual" | "xml";
}

/** Na ordem da tela: primeiro os que podem gerar crédito, depois as retenções. */
export const TAX_KINDS: TaxKind[] = ["pis", "cofins", "icms", "ibs", "cbs", "iss", "irrf", "inss", "csrf"];
export const TAX_LABELS: Record<TaxKind, string> = {
  pis: "PIS", cofins: "COFINS", icms: "ICMS", ibs: "IBS", cbs: "CBS", iss: "ISS retido", irrf: "IRRF retido", inss: "INSS retido", csrf: "CSRF retida",
};
/** Retenção não gera crédito. */
export const canCredit = (kind: TaxKind) => kind === "pis" || kind === "cofins" || kind === "icms" || kind === "ibs" || kind === "cbs";

export interface ExpenseMailFile {
  id: string;
  name: string;
  kind: "xml" | "pdf" | "image" | "archive";
  size: number;
  /** O valor da fatura saiu deste anexo. */
  was_read: boolean;
}

/** Fatura que chegou por e-mail, do remetente cadastrado na programação. */
export interface ExpenseMail {
  id: string;
  received_at: string;
  /** De onde saiu o valor: XML da nota, boleto, conta de consumo ou nada lido. */
  read_source: "xml" | "boleto" | "utility" | "none";
  amount: number | null;
  due_date: string | null;
  document_number: string | null;
  /** updated: mudou a despesa; unchanged: conferiu; diverged: despesa que não muda, com outro valor; unread: nada lido; unlinked: sem despesa. */
  outcome: "updated" | "unchanged" | "diverged" | "unread" | "unlinked";
  previous_amount: number | null;
  previous_due_date: string | null;
  resolved: boolean;
  files: ExpenseMailFile[];
}

/** A fatura na tela das faturas por e-mail, com a filial, o remetente e a despesa. */
export interface ExpenseMailRow extends ExpenseMail {
  branch_id: string;
  branch_name: string;
  sender_email: string;
  resolved_at: string | null;
  resolved_by_name: string | null;
  can_manage: boolean;
  expense: { id: string; month: string; amount: number; type_name: string; supplier_name: string } | null;
}

export interface ExpenseMailList {
  pending: number;
  rows: ExpenseMailRow[];
  /** Despesas que podem receber uma fatura sem despesa. */
  expenses: { id: string; branch_id: string; month: string; amount: number; type_name: string; supplier_name: string; description: string | null }[];
}

export const MAIL_SOURCE_LABELS: Record<ExpenseMail["read_source"], string> = {
  xml: "XML da nota", boleto: "boleto", utility: "conta de consumo", none: "nada lido",
};

const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const dayText = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(0, 4)}`;

/** O que aconteceu com a fatura que chegou, em uma frase para o operador. */
export function mailNote(mail: ExpenseMail): string {
  const read = mail.amount === null ? "" : `${money(mail.amount)}${mail.due_date ? `, vencimento ${dayText(mail.due_date)}` : ""} (${MAIL_SOURCE_LABELS[mail.read_source]})`;
  switch (mail.outcome) {
    case "updated": {
      const before = [
        mail.previous_amount !== null && mail.previous_amount !== mail.amount ? `valor era ${money(mail.previous_amount)}` : "",
        mail.previous_due_date && mail.due_date && mail.previous_due_date !== mail.due_date ? `vencimento era ${dayText(mail.previous_due_date)}` : "",
      ].filter(Boolean).join(" e ");
      return `Despesa atualizada para ${read}${before ? `: ${before}` : ""}.`;
    }
    case "unchanged":
      return `Fatura confere com a despesa: ${read}.`;
    case "diverged":
      return `Chegou fatura com valor diferente (${read}). A despesa não foi alterada porque já tem baixa, é parcelada ou está cancelada.`;
    case "unread":
      return "Não foi possível ler o valor nos anexos: abra o anexo e confira a despesa.";
    default:
      return read ? `Fatura sem despesa: ${read}.` : "Fatura sem despesa e sem valor lido: abra o anexo.";
  }
}

export type ExpenseStatus = "open" | "partial" | "paid" | "cancelled";

export interface ExpenseRow {
  id: string;
  branch_id: string;
  branch_name: string;
  type_id: string;
  type_name: string;
  supplier_id: string;
  supplier_name: string;
  description: string | null;
  document_number: string | null;
  competence: string;
  amount: number;
  /** Soma do valor a pagar das parcelas (com desconto, acréscimo e taxa de boleto). */
  amount_due: number;
  paid: number;
  /** Saldo pelo valor a pagar. */
  balance: number;
  status: ExpenseStatus;
  next_due: string | null;
  overdue: boolean;
  /** O que vence no mês da consulta (a despesa parcelada aparece em cada mês com a parte dele). */
  month_amount: number;
  month_amount_due: number;
  month_paid: number;
  month_balance: number;
  month_due_date: string;
  month_status: ExpenseStatus;
  cancel_reason: string | null;
  cancelled_at: string | null;
  cancelled_by_name: string | null;
  created_at: string;
  created_by_name: string | null;
  can_manage: boolean;
  /** Gerada por uma programação. */
  scheduled: boolean;
  /** Valor estimado, esperando a fatura. */
  amount_pending: boolean;
  can_adjust: boolean;
  taxes: ExpenseTax[];
  /** Faturas desta despesa que chegaram por e-mail, da mais nova para a mais antiga. */
  mails: ExpenseMail[];
  titles: ExpenseTitle[];
  allocations: ExpenseAllocation[];
}

export interface ExpenseList {
  today: string;
  month: string;
  rows: ExpenseRow[];
  by_type: { type_id: string; name: string; amount: number }[];
  by_branch: { branch_id: string; name: string; amount: number }[];
  total: number;
}

export interface ExpenseOptions {
  today: string;
  can_configure: boolean;
  types: { id: string; name: string; is_active: boolean; is_required: boolean; expenses: number }[];
  branches: { id: string; name: string; can_view: boolean; can_manage: boolean; can_configure: boolean; can_pay: boolean }[];
  suppliers: { id: string; name: string }[];
}

export const STATUS_LABELS: Record<ExpenseStatus, string> = { open: "Em aberto", partial: "Parcial", paid: "Paga", cancelled: "Cancelada" };

const MONTHS = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"];
/** "2026-03" vira "março de 2026". */
export const monthText = (month: string) => `${MONTHS[Number(month.slice(5, 7)) - 1]} de ${month.slice(0, 4)}`;

/** Mês vizinho de "aaaa-mm" (delta em meses). */
export function shiftMonth(month: string, delta: number): string {
  const index = Number(month.slice(0, 4)) * 12 + Number(month.slice(5, 7)) - 1 + delta;
  return `${String(Math.floor(index / 12)).padStart(4, "0")}-${String((index % 12) + 1).padStart(2, "0")}`;
}

/** Valor digitado (1.234,56 ou 1234.56) em centavos; inválido ou não positivo vale null. */
export function toCents(raw: string): number | null {
  const text = raw.trim();
  const normal = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  if (!/^\d{1,11}(\.\d{1,2})?$/.test(normal)) return null;
  const cents = Math.round(Number(normal) * 100);
  return cents > 0 ? cents : null;
}

/** Centavos como texto para a API ("1234.56"). */
export const centsText = (cents: number) => `${Math.floor(cents / 100)}.${String(cents % 100).padStart(2, "0")}`;
/** Centavos como o operador digita ("1234,56"). */
export const centsInput = (cents: number) => centsText(cents).replace(".", ",");

/** Mesmo dia nos meses seguintes; mês mais curto fica no último dia. */
export function addMonths(day: string, months: number): string {
  const [year, month, dayOfMonth] = day.split("-").map(Number);
  const index = year * 12 + (month - 1) + months;
  const targetYear = Math.floor(index / 12);
  const targetMonth = index % 12;
  const last = new Date(Date.UTC(targetYear, targetMonth + 1, 0)).getUTCDate();
  return `${String(targetYear).padStart(4, "0")}-${String(targetMonth + 1).padStart(2, "0")}-${String(Math.min(dayOfMonth, last)).padStart(2, "0")}`;
}

/** Soma dias a uma data (aaaa-mm-dd). */
export function addDays(day: string, days: number): string {
  const date = new Date(`${day}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() + days);
  return date.toISOString().slice(0, 10);
}

export interface InstallmentPlan {
  /** repeat: o valor em cada parcela (o do boleto); split: o valor total, dividido. */
  mode: "repeat" | "split";
  cents: number;
  /** O boleto em mãos é a parcela [from] de [total]; as anteriores já passaram e não entram. */
  from: number;
  total: number;
  /** Vencimento da parcela [from]. */
  firstDue: string;
  /** De quantos em quantos dias; null vale todo mês no mesmo dia. */
  everyDays: number | null;
}

export const MAX_INSTALLMENTS = 120;

/** Parcelas a lançar, da parcela em mãos até a última (no máximo 120). Na divisão, a última fica com a sobra. */
export function planInstallments(plan: InstallmentPlan): { position: number; dueDate: string; cents: number }[] {
  const size = Math.max(1, Math.min(MAX_INSTALLMENTS, plan.total - plan.from + 1));
  const each = plan.mode === "split" ? Math.floor(plan.cents / size) : plan.cents;
  return Array.from({ length: size }, (_, i) => ({
    position: plan.from + i,
    dueDate: plan.everyDays === null ? addMonths(plan.firstDue, i) : addDays(plan.firstDue, i * plan.everyDays),
    cents: plan.mode === "split" && i === size - 1 ? plan.cents - each * (size - 1) : each,
  }));
}

/** Número do título de uma parcela: "NF 10 3/12"; sem parcelar, o próprio documento. */
export function installmentNumber(document: string, position: number, total: number): string {
  const base = document.trim();
  if (total <= 1) return base;
  const suffix = `${position}/${total}`;
  return base === "" ? suffix : `${base.slice(0, 59 - suffix.length)} ${suffix}`;
}

/** Percentual digitado ("33,33") em centésimos de ponto; inválido vale null. */
export function toHundredths(raw: string): number | null {
  const normal = raw.trim().replace(",", ".");
  if (!/^\d{1,3}(\.\d{1,2})?$/.test(normal)) return null;
  const value = Math.round(Number(normal) * 100);
  return value > 0 && value <= 10000 ? value : null;
}

export interface ExpenseSchedule {
  id: string;
  type_id: string;
  type_name: string;
  branch_id: string;
  branch_name: string;
  supplier_id: string;
  supplier_name: string;
  description: string | null;
  due_day: number;
  amount: number;
  amount_kind: "fixed" | "variable";
  allocations: { branch_id: string; branch_name: string; percent: number }[];
  /** Vigência em meses (aaaa-mm); sem fim, ends_on vem nulo. */
  starts_on: string;
  ends_on: string | null;
  is_active: boolean;
  /** E-mail de quem manda a fatura desta conta. */
  sender_email: string | null;
  /** Último mês com despesa gerada. */
  last_competence: string | null;
}

/** Alíquota digitada ("1,65") em décimos de milésimo de ponto (16500); inválida vale null. */
export function toRate(raw: string): number | null {
  const normal = raw.trim().replace(",", ".");
  if (!/^\d{1,3}(\.\d{1,4})?$/.test(normal)) return null;
  const value = Math.round(Number(normal) * 10000);
  return value <= 1000000 ? value : null;
}

/** Valor do imposto: a base em centavos vezes a alíquota, arredondado para o centavo. */
export const taxCents = (baseCents: number, rate: number) => Math.round((baseCents * rate) / 1000000);

/** Valor que pode ser zero ("0", "0,00"), em centavos; inválido vale null. */
export function toCentsOrZero(raw: string): number | null {
  return /^0([.,]0{1,2})?$/.test(raw.trim()) ? 0 : toCents(raw);
}

/** O que a programação lançou ao ser salva, pelos vencimentos (aaaa-mm-dd). */
export function launchedText(dueDates: string[]): string {
  if (dueDates.length === 0) return "";
  const days = dueDates.map((day) => day.split("-").reverse().join("/")).join(" e ");
  return dueDates.length === 1 ? ` Despesa lançada com vencimento em ${days}.` : ` Despesas lançadas com vencimento em ${days}.`;
}
