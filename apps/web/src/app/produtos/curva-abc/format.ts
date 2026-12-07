// Textos da curva ABC de produtos, separados da tela para poderem ser testados.

export const CURVES = ["A", "B", "C", "D"] as const;
export type Curve = (typeof CURVES)[number];

export const DAY_MODES = [
  { value: "full", label: "Dia todo" },
  { value: "half", label: "Meio período" },
  { value: "closed", label: "Fechado" },
] as const;

export const WEEK_FIELDS = [
  { field: "monday", label: "Segunda" },
  { field: "tuesday", label: "Terça" },
  { field: "wednesday", label: "Quarta" },
  { field: "thursday", label: "Quinta" },
  { field: "friday", label: "Sexta" },
  { field: "saturday", label: "Sábado" },
  { field: "sunday", label: "Domingo" },
  { field: "holiday", label: "Feriados" },
] as const;

/** Número com vírgula e até `digits` casas, sem zeros sobrando: 10 → "10", 0.01 → "0,01", 64.2857 → "64,29". */
export function decimal(value: number | string, digits = 2): string {
  const number = Number(value);
  if (!Number.isFinite(number)) return "";
  return number.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

/** Lê o que a pessoa digitou ("2,5" ou "2.5"); vazio ou inválido vira NaN. */
export function parseDecimal(text: string): number {
  const clean = text.trim().replace(",", ".");
  return /^\d{1,6}(\.\d{1,2})?$/.test(clean) ? Number(clean) : Number.NaN;
}

/** Faixa de cada curva em palavras, pela média mensal: "10 ou mais", "de 5 a menos de 10". */
export function rangeText(min: number | string, above: number | string | null): string {
  return above === null ? `${decimal(min)} ou mais por mês` : `de ${decimal(min)} a menos de ${decimal(above)} por mês`;
}

/** Data ISO (aaaa-mm-dd) em dd/mm/aaaa, sem passar por fuso. */
export function dayText(iso: string): string {
  const [year, month, day] = iso.slice(0, 10).split("-");
  return `${day}/${month}/${year}`;
}

const WEEKDAYS = ["domingo", "segunda", "terça", "quarta", "quinta", "sexta", "sábado"];

/** Dia da semana de uma data ISO. */
export function weekdayText(iso: string): string {
  const [year, month, day] = iso.slice(0, 10).split("-").map(Number);
  return WEEKDAYS[new Date(Date.UTC(year, month - 1, day)).getUTCDay()];
}
