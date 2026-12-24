// O combinado com o fornecedor (aba Financeiro): textos, leitura do que foi digitado e a conferência dos
// títulos da nota. A escolha da forma comparada é a mesma do banco (app.supplier_term_option).

export interface PaymentOption {
  method: string;
  /** Dias de cada parcela, contados da emissão da nota. */
  days: number[];
  discount_percent: number;
  main: boolean;
}

/** O que está combinado, para conferir a nota que ainda não foi lançada. */
export interface Agreement {
  options: PaymentOption[];
  /** Por boleto: vazio não foi combinado; zero, o fornecedor não cobra. */
  bank_fee: number | null;
  branch_exception: boolean;
  issued_on: string;
}

export const METHOD_LABELS: Record<string, string> = {
  boleto: "Boleto",
  pix: "PIX",
  transfer: "Transferência",
  cash: "Dinheiro",
  card: "Cartão",
  check: "Cheque",
  debit: "Débito em conta",
  other: "Outra",
};

/** "28/35/42", "28 35 42" ou "à vista" em dias; null se não dá para ler, sai de ordem ou passa de 365. */
export function parseDays(raw: string): number[] | null {
  const text = raw.trim().toLowerCase().replace(/\s*dias?$/, "");
  if (/^[àa] ?vista$/.test(text)) return [0];
  const parts = text.split(/[\s/,;+-]+/).filter(Boolean);
  if (parts.length === 0 || parts.length > 24 || parts.some((part) => !/^\d{1,3}$/.test(part))) return null;
  const days = parts.map(Number);
  return days.every((day, index) => day <= 365 && (index === 0 || day > days[index - 1])) ? days : null;
}

export const daysInput = (days: number[]) => (days.length === 1 && days[0] === 0 ? "à vista" : days.join("/"));
export const daysText = (days: number[]) => (days.length === 1 && days[0] === 0 ? "à vista" : `${days.join("/")} ${days.length === 1 && days[0] === 1 ? "dia" : "dias"}`);

const percent = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 2 });
export function optionText(option: Pick<PaymentOption, "method" | "days" | "discount_percent">): string {
  const discount = option.discount_percent > 0 ? `, desconto de ${percent(option.discount_percent)}%` : "";
  return `${METHOD_LABELS[option.method] ?? option.method} ${daysText(option.days)}${discount}`;
}

const money = new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" });
export const feeText = (fee: number | null) => (fee === null ? "taxa não combinada" : fee === 0 ? "sem taxa de boleto" : `taxa de ${money.format(fee)} por boleto`);

export function addDays(iso: string, days: number): string {
  const [year, month, day] = iso.split("-").map(Number);
  return new Date(Date.UTC(year, month - 1, day + days)).toISOString().slice(0, 10);
}

/** A forma comparada: mesmo número de parcelas e nenhum prazo menor, com a principal na frente; senão, a principal. */
export function pickOption(options: PaymentOption[], issuedOn: string, dues: string[]): PaymentOption | null {
  const sorted = [...dues].sort();
  const ranked = [...options.filter((option) => option.main), ...options.filter((option) => !option.main)];
  const fits = (option: PaymentOption) => option.days.length === sorted.length && option.days.every((days, index) => sorted[index] >= addDays(issuedOn, days));
  return ranked.find(fits) ?? ranked[0] ?? null;
}

export interface TitleCheck {
  /** Vencimento combinado, quando o título vence antes dele. */
  due: string | null;
  /** Taxa combinada, quando a do título é maior. */
  fee: number | null;
}

/** Confere os títulos digitados: o que está fora em cada um e, no conjunto, o número de parcelas combinado. */
export function checkTitles(agreement: Agreement, titles: { due: string; fee: number }[]): { option: PaymentOption | null; count: number | null; titles: TitleCheck[] } {
  const option = pickOption(agreement.options, agreement.issued_on, titles.map((title) => title.due));
  const order = titles.map((_, index) => index).sort((a, b) => (titles[a].due < titles[b].due ? -1 : titles[a].due > titles[b].due ? 1 : a - b));
  const checks = titles.map<TitleCheck>((title) => ({ due: null, fee: agreement.bank_fee !== null && title.fee > agreement.bank_fee ? agreement.bank_fee : null }));
  order.forEach((index, position) => {
    const days = option?.days[position];
    if (days === undefined || titles[index].due === "") return;
    const agreed = addDays(agreement.issued_on, days);
    if (titles[index].due < agreed) checks[index].due = agreed;
  });
  return { option, count: option && option.days.length !== titles.length ? option.days.length : null, titles: checks };
}
