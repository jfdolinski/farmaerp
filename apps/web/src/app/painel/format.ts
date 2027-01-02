// Números do painel: dinheiro, quantidades, porcentagens e a variação contra o período anterior.

const brlFormat = new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" });
const intFormat = new Intl.NumberFormat("pt-BR", { maximumFractionDigits: 0 });
const decimalFormat = new Intl.NumberFormat("pt-BR", { minimumFractionDigits: 1, maximumFractionDigits: 2 });
const compactFormat = new Intl.NumberFormat("pt-BR", { notation: "compact", maximumFractionDigits: 1 });

export const brl = (value: number | null | undefined) => (value === null || value === undefined ? "—" : brlFormat.format(value));
export const integer = (value: number | null | undefined) => (value === null || value === undefined ? "—" : intFormat.format(value));
export const decimal = (value: number | null | undefined) => (value === null || value === undefined ? "—" : decimalFormat.format(value));
export const percent = (value: number | null | undefined) => (value === null || value === undefined ? "—" : `${decimalFormat.format(value)}%`);
export const compactBrl = (value: number) => `R$ ${compactFormat.format(value)}`;

/** Variação em %: null quando o anterior é zero (não dá para comparar). */
export function change(current: number | null | undefined, previous: number | null | undefined): number | null {
  if (current === null || current === undefined || previous === null || previous === undefined || previous === 0) return null;
  return ((current - previous) / Math.abs(previous)) * 100;
}

/** Variação em pontos percentuais (para o que já é porcentagem). */
export function points(current: number | null | undefined, previous: number | null | undefined): number | null {
  if (current === null || current === undefined || previous === null || previous === undefined) return null;
  return current - previous;
}

/** dd/mm a partir de aaaa-mm-dd. */
export const dayMonth = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}`;
export const fullDate = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(0, 4)}`;

export const PAYMENT_LABELS: Record<string, string> = {
  cash: "Dinheiro",
  credit_card: "Cartão de crédito",
  debit_card: "Cartão de débito",
  pix: "PIX",
  agreement: "Convênio",
  return_credit: "Crédito de devolução",
  store_credit: "Crediário",
  cashback: "Cashback",
  // Forma da nota importada sem equivalente no sistema (cheque, boleto, vale...).
  other: "Outros",
};

/** Dia de hoje em Brasília (aaaa-mm-dd). */
export function todayInBrazil(now = new Date()): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(now);
}

export function addDays(iso: string, days: number): string {
  const date = new Date(`${iso}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() + days);
  return date.toISOString().slice(0, 10);
}

/** Atalhos de período a partir de hoje. A semana vai de segunda a domingo. */
export function presets(today: string): { id: string; label: string; from: string; to: string }[] {
  const first = `${today.slice(0, 8)}01`;
  const lastMonthEnd = addDays(first, -1);
  const yesterday = addDays(today, -1);
  // Domingo da semana passada: hoje menos o dia da semana (segunda = 1 ... domingo = 7).
  const weekday = new Date(`${today}T12:00:00Z`).getUTCDay() || 7;
  const lastWeekEnd = addDays(today, -weekday);
  return [
    { id: "hoje", label: "Hoje", from: today, to: today },
    { id: "ontem", label: "Ontem", from: yesterday, to: yesterday },
    { id: "7d", label: "7 dias", from: addDays(today, -6), to: today },
    { id: "semana-passada", label: "Semana passada", from: addDays(lastWeekEnd, -6), to: lastWeekEnd },
    { id: "30d", label: "30 dias", from: addDays(today, -29), to: today },
    { id: "mes", label: "Este mês", from: first, to: today },
    { id: "mes-passado", label: "Mês passado", from: `${lastMonthEnd.slice(0, 8)}01`, to: lastMonthEnd },
  ];
}

/** Com o que o painel compara: valor do endereço (?comp=), o que a API usa e o nome na tela. */
export const COMPARISONS = [
  ["semana", "weekday", "Mesmo dia da semana"],
  ["anterior", "previous", "Período anterior"],
  ["util", "business_day", "Mesmo dia útil do mês"],
  ["dia", "month_day", "Mesmo dia do mês"],
  ["ano", "year", "Ano passado"],
] as const;

/** A comparação do endereço; sem escolha vale o mesmo dia da semana, até a mesma hora. */
export function comparison(params: Record<string, string>): { compare: string; cut: boolean } {
  const found = COMPARISONS.find(([param]) => param === params.comp);
  return { compare: (found ?? COMPARISONS[0])[1], cut: params.hora !== "0" };
}

/** "há 5 minutos", "há 2 horas". */
export function ago(iso: string | null, now = Date.now()): string {
  if (!iso) return "ainda não atualizado";
  const minutes = Math.max(0, Math.round((now - new Date(iso).getTime()) / 60_000));
  if (minutes < 1) return "agora há pouco";
  if (minutes < 60) return `há ${minutes} min`;
  const hours = Math.round(minutes / 60);
  return `há ${hours} ${hours === 1 ? "hora" : "horas"}`;
}

/** Clima de um dia em texto: "chuva de 12,4 mm, 17° a 28°". Sem medida, "sem medida". */
export function weatherText(day: { rain_mm: number | null; temp_min: number | null; temp_max: number | null; temp_avg: number | null }): string {
  const degrees = (value: number) => `${Math.round(value)}°`;
  const parts: string[] = [];
  if (day.rain_mm !== null) parts.push(day.rain_mm >= 0.1 ? `chuva de ${decimal(day.rain_mm)} mm` : "sem chuva");
  if (day.temp_min !== null && day.temp_max !== null) parts.push(`${degrees(day.temp_min)} a ${degrees(day.temp_max)}`);
  else if (day.temp_max !== null) parts.push(`máxima de ${degrees(day.temp_max)}`);
  else if (day.temp_avg !== null) parts.push(`média de ${degrees(day.temp_avg)}`);
  else if (day.temp_min !== null) parts.push(`mínima de ${degrees(day.temp_min)}`);
  return parts.length > 0 ? parts.join(", ") : "sem medida";
}

/** Efeito em % com sinal: "+12,5%", "-20,0%"; sem dado, "—". */
export function signedPercent(value: number | null | undefined): string {
  if (value === null || value === undefined) return "—";
  const rounded = Math.round(value * 10) / 10;
  return `${rounded > 0 ? "+" : ""}${decimal(rounded)}%`;
}

/** Tom de um efeito em %: até 5% para cima ou para baixo é igual. */
export const effectTone = (value: number | null | undefined): "good" | "bad" | "flat" =>
  value === null || value === undefined || Math.abs(value) < 5 ? "flat" : value > 0 ? "good" : "bad";

/** Parte do total, em %. Sem total, null. */
export const share = (part: number, total: number): number | null => (total > 0 ? Math.round((1000 * part) / total) / 10 : null);

/** Espera em minutos e segundos: "1 min 05 s". */
export function waitText(seconds: number | null): string {
  if (seconds === null) return "—";
  const rest = Math.round(seconds) % 60;
  const minutes = Math.floor(Math.round(seconds) / 60);
  return minutes === 0 ? `${rest} s` : `${minutes} min ${String(rest).padStart(2, "0")} s`;
}

/** Tempo contado: "3 h 20 min". */
export function workedText(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes} min`;
  return `${Math.floor(minutes / 60)} h ${String(minutes % 60).padStart(2, "0")} min`;
}
