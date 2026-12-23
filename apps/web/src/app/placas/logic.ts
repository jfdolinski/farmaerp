// Regras de tela das plaquinhas, sem React: situações, contagem e a lista digitada na conferência.

export type CardStatus = "available" | "in_use" | "not_returned" | "lost" | "damaged" | "off";

export const STATE_LABEL: Record<CardStatus, string> = {
  available: "Disponível",
  in_use: "Em uso",
  not_returned: "Não voltou",
  lost: "Perdida",
  damaged: "Danificada",
  off: "Desligada",
};

export const EVENT_LABEL: Record<string, string> = {
  registered: "Cadastrada",
  checked: "Vista na loja",
  found: "Voltou a ficar disponível",
  lost: "Perdida",
  damaged: "Danificada",
  off: "Desligada",
  deleted: "Excluída",
};

export type Filter = "all" | "available" | "in_use" | "not_returned" | "lost" | "out_of_use";

/** Os números do resumo, na ordem da tela. "Fora de uso" junta as danificadas e as desligadas. */
export const FILTERS: { id: Filter; label: string }[] = [
  { id: "all", label: "Total" },
  { id: "available", label: "Disponíveis" },
  { id: "in_use", label: "Em uso" },
  { id: "not_returned", label: "Não voltaram" },
  { id: "lost", label: "Perdidas" },
  { id: "out_of_use", label: "Fora de uso" },
];

export function matches(state: CardStatus, filter: Filter): boolean {
  if (filter === "all") return true;
  if (filter === "out_of_use") return state === "damaged" || state === "off";
  return state === filter;
}

export function countBy(cards: { state: CardStatus }[]): Record<Filter, number> {
  const count = { all: 0, available: 0, in_use: 0, not_returned: 0, lost: 0, out_of_use: 0 };
  for (const card of cards) for (const { id } of FILTERS) if (matches(card.state, id)) count[id] += 1;
  return count;
}

/** "1-30, 32, 35" (vírgula, ponto e vírgula, espaço ou linha) vira a lista de números. Null: não deu para entender. */
export function parseNumbers(text: string): number[] | null {
  const parts = text
    .replace(/\s*(?:-|–|\ba\b)\s*/gi, "-")
    .split(/[\s,;]+/)
    .filter(Boolean);
  if (parts.length === 0) return null;
  const numbers = new Set<number>();
  for (const part of parts) {
    const range = /^(\d{1,4})(?:-(\d{1,4}))?$/.exec(part);
    if (!range) return null;
    const from = Number(range[1]);
    const to = range[2] === undefined ? from : Number(range[2]);
    if (from < 1 || to < from) return null;
    for (let n = from; n <= to; n += 1) numbers.add(n);
  }
  return [...numbers].sort((a, b) => a - b);
}

/** Lista de números curta de ler: 1, 2, 3, 7 vira "1 a 3, 7". */
export function formatNumbers(numbers: number[]): string {
  const sorted = [...numbers].sort((a, b) => a - b);
  const parts: string[] = [];
  for (let start = 0; start < sorted.length; ) {
    let end = start;
    while (end + 1 < sorted.length && sorted[end + 1] === sorted[end] + 1) end += 1;
    if (end - start >= 2) parts.push(`${sorted[start]} a ${sorted[end]}`);
    else for (let i = start; i <= end; i += 1) parts.push(String(sorted[i]));
    start = end + 1;
  }
  return parts.join(", ");
}

export const dateTimeText = (iso: string) =>
  new Date(iso).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });
