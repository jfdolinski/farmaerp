// Textos dos descontos automáticos, usados pelas páginas do servidor e pelos formulários.

export const DISCOUNT_KINDS: { code: string; label: string; hint: string }[] = [
  { code: "product", label: "Percentual fixo", hint: "Desconto fixo para o alvo escolhido." },
  { code: "promotion", label: "Promoção", hint: "Percentual, ou preço promocional quando é de um produto, com início e fim." },
  { code: "buy_x_pay_y", label: "Leve X, pague Y", hint: "A cada X unidades do mesmo produto, o cliente paga Y." },
  { code: "quantity", label: "Progressivo por quantidade", hint: "Percentual a partir da unidade escolhida do mesmo produto (por exemplo, a 2ª)." },
  { code: "payment_method", label: "Forma de pagamento", hint: "Vale quando a venda inteira é paga nesta forma." },
  { code: "customer_group", label: "Grupo de clientes", hint: "Vale para os clientes do grupo." },
  { code: "agreement", label: "Convênio", hint: "Vale quando a venda usa o convênio." },
  { code: "birthday", label: "Aniversariante do mês", hint: "Vale no mês do aniversário do cliente." },
  { code: "cart_total", label: "Faixa de valor da compra", hint: "Vale a partir do valor da compra, sem os descontos." },
  { code: "coupon", label: "Cupom", hint: "Vale quando o caixa digita o código do cupom." },
];

export const kindLabel = (code: string) => DISCOUNT_KINDS.find((kind) => kind.code === code)?.label ?? code;

export const PAYMENT_METHODS: Record<string, string> = {
  cash: "Dinheiro",
  credit_card: "Cartão de crédito",
  debit_card: "Cartão de débito",
  pix: "PIX",
  agreement: "Convênio",
};

export const STACKING_LABELS: Record<string, string> = {
  cumulative: "Acumulável",
  exclusive: "Exclusiva",
};

export const STATUS_LABELS: Record<string, string> = {
  active: "Em vigor",
  scheduled: "Agendado",
  expired: "Vencido",
  ended: "Encerrado",
};

const brl = (value: string | number) => Number(value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const percent = (value: string | number) => `${Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`;

export interface DiscountRow {
  id: string;
  name: string;
  kind: string;
  level: string;
  target_name: string | null;
  branch_id: string | null;
  branch_name: string | null;
  percent: string | null;
  buy_quantity: number | null;
  pay_quantity: number | null;
  min_quantity: number | null;
  payment_method: string | null;
  customer_group_name: string | null;
  agreement_name: string | null;
  min_total: string | null;
  coupon: string | null;
  stacking: string;
  valid_from: string;
  valid_to: string | null;
  ended_at: string | null;
  reason: string | null;
  status: string;
  /** Promoção de preço fixo (importada pela planilha). */
  promo_price: string | null;
  /** Última prorrogação. */
  extension?: { at: string; previous_end: string; user_name: string | null } | null;
  /** Dados do produto, quando o desconto é de um produto só; fabricante e agrupamento também vêm do alvo. */
  product_id?: string | null;
  product_code?: number | null;
  product_name?: string | null;
  barcode?: string | null;
  manufacturer?: string | null;
  ncm?: string | null;
  department?: string | null;
  category?: string | null;
  subcategory?: string | null;
}

export interface DiscountPage {
  total: number;
  page: number;
  page_size: number;
  rows: DiscountRow[];
}

/** Filtro de situação da grade; vazio é o padrão (em vigor e agendados). */
export const STATUS_FILTERS: { value: string; label: string }[] = [
  { value: "", label: "Em vigor e agendados" },
  { value: "active", label: "Em vigor" },
  { value: "scheduled", label: "Agendados" },
  { value: "expired", label: "Vencidos" },
  { value: "ended", label: "Excluídos (encerrados)" },
  { value: "all", label: "Todos" },
];

/** "30049099" → "3004.90.99". */
export const ncmText = (ncm: string | null | undefined) =>
  ncm && /^\d{8}$/.test(ncm) ? `${ncm.slice(0, 4)}.${ncm.slice(4, 6)}.${ncm.slice(6)}` : (ncm ?? "");

/** Departamento › categoria › subcategoria, como na tela de Produtos. */
export const groupingText = (row: DiscountRow) => [row.department, row.category, row.subcategory].filter(Boolean).join(" › ");

/** O que o desconto dá, em uma frase. */
export function discountText(row: DiscountRow): string {
  if (row.promo_price !== null) return `Por ${brl(row.promo_price)}`;
  switch (row.kind) {
    case "buy_x_pay_y":
      return `Leve ${row.buy_quantity}, pague ${row.pay_quantity}`;
    case "quantity":
      return `${percent(row.percent ?? 0)} a partir da ${row.min_quantity}ª unidade`;
    case "payment_method":
      return `${percent(row.percent ?? 0)} pagando em ${PAYMENT_METHODS[row.payment_method ?? ""]?.toLowerCase() ?? row.payment_method}`;
    case "customer_group":
      return `${percent(row.percent ?? 0)} para o grupo ${row.customer_group_name ?? ""}`;
    case "agreement":
      return `${percent(row.percent ?? 0)} no convênio ${row.agreement_name ?? ""}`;
    case "birthday":
      return `${percent(row.percent ?? 0)} no mês do aniversário`;
    case "cart_total":
      return `${percent(row.percent ?? 0)} em compras a partir de ${brl(row.min_total ?? 0)}`;
    case "coupon":
      return `${percent(row.percent ?? 0)} com o cupom ${row.coupon}`;
    default:
      return percent(row.percent ?? 0);
  }
}

/** Dia (aaaa-mm-dd) no horário de Brasília. */
export function brasiliaDay(date: Date): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(date);
}

/** Último dia em que o desconto vale: ele acaba à meia-noite depois desse dia. */
export const lastValidDay = (validTo: string) => brasiliaDay(new Date(Date.parse(validTo) - 1));

/** "2027-01-10" → "10/01/2027". */
export const shortDay = (day: string) => day.split("-").reverse().join("/");

export function addDays(day: string, days: number): string {
  return new Date(Date.parse(`${day}T00:00:00Z`) + days * 86_400_000).toISOString().slice(0, 10);
}

/** Dias do filtro "Fim de / até" como a API compara: o desconto que vale até o dia 10 acaba à 0h do dia 11. */
export const endFilter = (from: string, to: string) => ({
  from: from && `${from}T00:00:00.001-03:00`,
  to: to && `${addDays(to, 1)}T00:00:00.000-03:00`,
});

/** Nova data final: um dia só para todos ou mais alguns dias para cada um. */
export type ExtensionChoice = { days: number } | { day: string };

/** Novo último dia do desconto. Nos vencidos, os dias contam a partir de hoje. */
export function extendedDay(validTo: string, choice: ExtensionChoice, today: string): string {
  if ("day" in choice) return choice.day;
  const last = lastValidDay(validTo);
  return addDays(last > today ? last : today, choice.days);
}

/** Por que a data não serve. Vazio: pode prorrogar. */
export function extensionProblem(validTo: string, day: string, today: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) return "Escolha a nova data final.";
  if (day > "2099-12-30") return "A data é longe demais.";
  if (day <= lastValidDay(validTo)) return "Precisa ser depois do fim atual.";
  if (day < today) return "Esse dia já passou.";
  return null;
}

/** Descontos que terminam em até dois dias (aviso do login). */
export interface EndingDiscounts {
  from: string;
  to: string;
  total: number;
  rows: { id: string; name: string; level: string; target_name: string | null; branch_name: string | null; last_day: string }[];
}

/** "hoje", "amanhã" ou "em 03/01/2027". */
export function endingText(day: string, today: string): string {
  if (day === today) return "termina hoje";
  return day === addDays(today, 1) ? "termina amanhã" : `termina em ${shortDay(day)}`;
}

/** Padrões do novo desconto por produto: Exclusiva, rede inteira, de hoje ao último dia do mês. */
export function promotionDefaults(now: Date) {
  const today = brasiliaDay(now);
  const [year, month] = today.split("-").map(Number);
  const lastDay = new Date(Date.UTC(year, month, 0)).getUTCDate();
  return {
    stacking: "exclusive",
    branchId: "",
    start: today,
    end: `${year}-${String(month).padStart(2, "0")}-${String(lastDay).padStart(2, "0")}`,
    reason: "",
  };
}

/** Número digitado com vírgula ou ponto ("1.234,56", "7,5", "10"). Vazio ou inválido: null. */
export function readDecimal(raw: string): number | null {
  const text = raw.trim();
  if (!text) return null;
  const normal = text.includes(",") ? text.replaceAll(".", "").replace(",", ".") : text;
  if (!/^\d+(\.\d+)?$/.test(normal)) return null;
  return Number(normal);
}

/** Preço final da promoção: percentual sobre o preço atual ou o próprio preço promocional. */
export function promotionFinalPrice(price: number | null, mode: "percent" | "price", value: number | null): number | null {
  if (value === null || value <= 0) return null;
  if (mode === "price") return value;
  if (price === null || value > 100) return null;
  return Math.round(price * (100 - value)) / 100;
}

/** O que cada linha do novo desconto tem digitado; cada tipo usa só os campos dele. */
export interface DiscountDraft {
  level: string;
  kind: string;
  mode: "percent" | "price";
  /** Percentual ou preço promocional. */
  value: string;
  buy: string;
  pay: string;
  from: string;
  method: string;
  customerGroupId: string;
  agreementId: string;
  minTotal: string;
  coupon: string;
  start: string;
  end: string;
}

export const EMPTY_DRAFT = {
  kind: "promotion",
  mode: "percent" as DiscountDraft["mode"],
  value: "",
  buy: "",
  pay: "",
  from: "2",
  method: "",
  customerGroupId: "",
  agreementId: "",
  minTotal: "",
  coupon: "",
};

const whole = (raw: string) => (/^\d{1,3}$/.test(raw.trim()) ? Number(raw) : null);

/** O que falta ou está errado na linha, antes de enviar. Vazio: pode gravar. */
export function draftProblem(row: DiscountDraft): string | null {
  if (row.kind === "buy_x_pay_y") {
    const buy = whole(row.buy);
    const pay = whole(row.pay);
    if (buy === null || buy < 2 || buy > 99) return "Digite quantas unidades o cliente leva (de 2 a 99).";
    if (pay === null || pay < 1) return "Digite quantas unidades o cliente paga.";
    if (pay >= buy) return "O cliente precisa pagar menos unidades do que leva.";
  } else {
    const value = readDecimal(row.value);
    const price = row.kind === "promotion" && row.mode === "price";
    if (value === null || value <= 0) return price ? "Digite o preço promocional." : "Digite o percentual.";
    if (!price && value > 100) return "O percentual vai até 100.";
  }
  if (row.kind === "quantity") {
    const from = whole(row.from);
    if (from === null || from < 2 || from > 99) return "Digite a partir de qual unidade vale (de 2 a 99).";
  }
  if (row.kind === "payment_method" && !row.method) return "Escolha a forma de pagamento.";
  if (row.kind === "customer_group" && !row.customerGroupId) return "Escolha o grupo de clientes.";
  if (row.kind === "agreement" && !row.agreementId) return "Escolha o convênio.";
  if (row.kind === "cart_total" && !(Number(readDecimal(row.minTotal)) > 0)) return "Digite o valor da compra.";
  if (row.kind === "coupon" && !/^[A-Za-z0-9]{3,20}$/.test(row.coupon.trim())) return "O cupom tem de 3 a 20 letras ou números.";
  if (!row.start) return "Preencha o início.";
  if (row.kind === "promotion" && !row.end) return "A promoção precisa do fim.";
  if (row.end && row.end < row.start) return "O fim é antes do início.";
  return null;
}

/** Só os campos do tipo, como a API recebe. */
export function draftFields(row: DiscountDraft) {
  const of = <T>(kind: string, value: T) => (row.kind === kind ? value : null);
  const price = row.kind === "promotion" && row.mode === "price";
  return {
    percent: row.kind === "buy_x_pay_y" || price ? null : readDecimal(row.value),
    promoPrice: price ? readDecimal(row.value) : null,
    buyQuantity: of("buy_x_pay_y", whole(row.buy)),
    payQuantity: of("buy_x_pay_y", whole(row.pay)),
    minQuantity: of("quantity", whole(row.from)),
    paymentMethod: of("payment_method", row.method),
    customerGroupId: of("customer_group", row.customerGroupId),
    agreementId: of("agreement", row.agreementId),
    minTotal: of("cart_total", readDecimal(row.minTotal)),
    coupon: of("coupon", row.coupon.trim()),
  };
}

/** Preço final do produto com o desconto da linha; vazio enquanto falta digitar ou sem preço. */
export function draftFinalText(row: DiscountDraft, price: number | null): string | null {
  if (row.kind === "buy_x_pay_y") {
    const buy = whole(row.buy);
    const pay = whole(row.pay);
    return price === null || !buy || !pay || pay >= buy ? null : `${buy} por ${brl(Math.round(price * 100) * pay / 100)}`;
  }
  const final = promotionFinalPrice(price, row.kind === "promotion" ? row.mode : "percent", readDecimal(row.value));
  if (final === null) return null;
  return row.kind === "quantity" ? `${brl(final)} a partir da ${whole(row.from) ?? "?"}ª` : brl(final);
}
