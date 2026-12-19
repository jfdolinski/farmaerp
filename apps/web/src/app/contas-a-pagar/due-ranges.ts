// Filtros rápidos de vencimento das contas a pagar. Sem React e sem imports: os testes rodam direto
// no Node (due-ranges.test.mjs).

export const DUE_FILTERS = [
  ["hoje", "Hoje"],
  ["amanha", "Amanhã"],
  ["semana", "Esta semana"],
  ["proxima-semana", "Próxima semana"],
  ["mes", "Este mês"],
  ["proximo-mes", "Próximo mês"],
] as const;

export type DueFilter = (typeof DUE_FILTERS)[number][0];

export const isDueFilter = (value: string): value is DueFilter => DUE_FILTERS.some(([id]) => id === value);

const iso = (date: Date) => date.toISOString().slice(0, 10);
const shift = (day: string, days: number) => {
  const date = new Date(`${day}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() + days);
  return date;
};

/** Hoje no horário de Brasília (AAAA-MM-DD). */
export function todayInBrazil(now: Date = new Date()): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo", year: "numeric", month: "2-digit", day: "2-digit" }).format(now);
}

/** Período de vencimento do filtro, a partir de hoje. A semana vai de segunda a domingo. */
export function dueRange(today: string, filter: DueFilter): { from: string; to: string } {
  const base = shift(today, 0);
  // Dias desde a segunda-feira (domingo conta 6).
  const sinceMonday = (base.getUTCDay() + 6) % 7;
  const month = (offset: number) => {
    const first = new Date(Date.UTC(base.getUTCFullYear(), base.getUTCMonth() + offset, 1, 12));
    const last = new Date(Date.UTC(base.getUTCFullYear(), base.getUTCMonth() + offset + 1, 0, 12));
    return { from: iso(first), to: iso(last) };
  };
  switch (filter) {
    case "hoje":
      return { from: today, to: today };
    case "amanha":
      return { from: iso(shift(today, 1)), to: iso(shift(today, 1)) };
    case "semana":
      return { from: iso(shift(today, -sinceMonday)), to: iso(shift(today, 6 - sinceMonday)) };
    case "proxima-semana":
      return { from: iso(shift(today, 7 - sinceMonday)), to: iso(shift(today, 13 - sinceMonday)) };
    case "mes":
      return month(0);
    case "proximo-mes":
      return month(1);
  }
}

/**
 * Valor digitado (1.234,56 ou 1234.56) para o texto que a API recebe (1234.56). Vazio vale zero; o
 * que não é número vai como está, e a API recusa com o código do erro.
 */
export function amountText(raw: string): string {
  const text = raw.trim().replace(/^R\$\s*/i, "");
  if (text === "") return "0";
  return text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
}
