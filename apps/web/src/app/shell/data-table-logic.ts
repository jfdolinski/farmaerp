/**
 * Regras da tabela das listas (pesquisa única, ordem, páginas e colunas escolhidas pela pessoa).
 * Sem React e sem imports: os testes rodam direto no Node (data-table.test.mjs).
 */

export interface TableColumn<Row> {
  id: string;
  label: string;
  /** Texto mostrado e usado na pesquisa. */
  text: (row: Row) => string;
  /** Valor para ordenar (número ou texto). */
  sort: (row: Row) => number | string;
  numeric?: boolean;
  /** Começa oculta (a pessoa mostra pelo editor de colunas). */
  hidden?: boolean;
}

/** Alinhamento do texto da coluna; o padrão é centralizado. */
export type ColumnAlign = "left" | "center" | "right";
export const COLUMN_ALIGNS: readonly ColumnAlign[] = ["left", "center", "right"];

/** Preferências guardadas no navegador, por pessoa e por tabela. */
export interface TablePrefs {
  /** Notas por página; 0 = todas. */
  pageSize: number;
  /** Ordem das colunas (ids); colunas novas entram no fim, na ordem padrão. */
  order: string[];
  /** Colunas que a pessoa ocultou. */
  hidden: string[];
  /** Colunas que a pessoa alinhou à esquerda ou à direita. */
  align: Record<string, ColumnAlign>;
}

/** Opções de quantidade por página; 0 = todas. */
export const PAGE_SIZES = [10, 20, 40, 80, 100, 0] as const;
export const DEFAULT_PAGE_SIZE = 10;

/** Sem acento e em minúsculas, para "sao" achar "São". */
export const fold = (value: string) => value.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();

/** Sem pontuação, para o CNPJ ou a chave achar com ou sem ".", "/" e "-". */
const bare = (value: string) => value.replace(/[.\-/]/g, "");

/** Preferências padrão das colunas: a ordem da tela e as que começam ocultas. */
export function defaultPrefs<Row>(columns: TableColumn<Row>[]): TablePrefs {
  return { pageSize: DEFAULT_PAGE_SIZE, order: columns.map((c) => c.id), hidden: columns.filter((c) => c.hidden).map((c) => c.id), align: {} };
}

/**
 * Lê o que estava guardado. Qualquer coisa estragada vale o padrão; colunas que não existem mais
 * somem e colunas novas entram no fim (visíveis, a menos que comecem ocultas).
 */
export function parsePrefs<Row>(raw: string | null, columns: TableColumn<Row>[]): TablePrefs {
  const base = defaultPrefs(columns);
  if (!raw) return base;
  let data: unknown;
  try {
    data = JSON.parse(raw);
  } catch {
    return base;
  }
  if (typeof data !== "object" || data === null) return base;
  const record = data as Record<string, unknown>;
  const ids = new Set(base.order);
  const strings = (value: unknown) => (Array.isArray(value) ? value.filter((v): v is string => typeof v === "string" && ids.has(v)) : null);
  const savedOrder = strings(record.order);
  const savedHidden = strings(record.hidden);
  const pageSize = (PAGE_SIZES as readonly number[]).includes(record.pageSize as number) ? (record.pageSize as number) : base.pageSize;
  const order = savedOrder ? [...new Set(savedOrder)] : [];
  const known = new Set(savedOrder ?? []);
  for (const id of base.order) if (!order.includes(id)) order.push(id);
  // Coluna nova (não estava na ordem guardada) segue o padrão dela.
  const hidden = savedHidden
    ? [...savedHidden, ...base.hidden.filter((id) => !known.has(id) && !savedHidden.includes(id))]
    : base.hidden;
  const savedAlign = typeof record.align === "object" && record.align !== null ? (record.align as Record<string, unknown>) : {};
  const align: Record<string, ColumnAlign> = {};
  for (const id of base.order) {
    const value = savedAlign[id];
    if (value === "left" || value === "right") align[id] = value;
  }
  return keepOneVisible({ pageSize, order, hidden, align });
}

/** Pelo menos uma coluna fica à vista. */
function keepOneVisible(prefs: TablePrefs): TablePrefs {
  if (prefs.order.some((id) => !prefs.hidden.includes(id))) return prefs;
  return { ...prefs, hidden: prefs.hidden.filter((id) => id !== prefs.order[0]) };
}

/** Colunas na ordem da pessoa, só as visíveis. */
export function visibleColumns<C extends { id: string }>(columns: C[], prefs: TablePrefs): C[] {
  const byId = new Map(columns.map((c) => [c.id, c]));
  return prefs.order.filter((id) => !prefs.hidden.includes(id)).map((id) => byId.get(id)!).filter(Boolean);
}

/** Mostra ou oculta uma coluna (a última visível não some). */
export function toggleColumn(prefs: TablePrefs, id: string): TablePrefs {
  if (prefs.hidden.includes(id)) return { ...prefs, hidden: prefs.hidden.filter((h) => h !== id) };
  const visible = prefs.order.filter((o) => !prefs.hidden.includes(o));
  if (visible.length <= 1) return prefs;
  return { ...prefs, hidden: [...prefs.hidden, id] };
}

export const alignOf = (prefs: TablePrefs, id: string): ColumnAlign => prefs.align[id] ?? "center";

/** Alinha o texto da coluna; centralizado é o padrão e não fica guardado. */
export function alignColumn(prefs: TablePrefs, id: string, value: ColumnAlign): TablePrefs {
  const align = { ...prefs.align };
  if (value === "center") delete align[id];
  else align[id] = value;
  return { ...prefs, align };
}

/** Leva a coluna para a posição de outra (arrastar) ou um passo para cima/baixo (setas). */
export function moveColumn(prefs: TablePrefs, id: string, to: number): TablePrefs {
  const from = prefs.order.indexOf(id);
  if (from < 0) return prefs;
  const target = Math.max(0, Math.min(prefs.order.length - 1, to));
  if (target === from) return prefs;
  const order = prefs.order.filter((o) => o !== id);
  order.splice(target, 0, id);
  return { ...prefs, order };
}

/**
 * Pesquisa única: cada palavra digitada precisa aparecer em alguma coluna visível (sem acento, sem
 * diferença de maiúscula, e o número com ou sem pontuação).
 */
export function searchRows<Row>(rows: Row[], columns: TableColumn<Row>[], query: string): Row[] {
  const words = fold(query).split(/\s+/).filter(Boolean);
  if (words.length === 0) return rows;
  return rows.filter((row) => {
    const text = fold(columns.map((c) => c.text(row)).join("\u0001"));
    const plain = bare(text);
    return words.every((word) => text.includes(word) || plain.includes(bare(word)));
  });
}

export function sortRows<Row>(rows: Row[], column: TableColumn<Row> | undefined, desc: boolean): Row[] {
  if (!column) return rows;
  return [...rows].sort((x, y) => {
    const a = column.sort(x);
    const b = column.sort(y);
    const order = typeof a === "number" && typeof b === "number" ? a - b : String(a).localeCompare(String(b), "pt-BR");
    return desc ? -order : order;
  });
}

/** Página pedida, presa entre a primeira e a última. [size] 0 = todas numa página só. */
export function pageOf(total: number, size: number, page: number): { page: number; pages: number; start: number; end: number } {
  const pages = size === 0 ? 1 : Math.max(1, Math.ceil(total / size));
  const current = Math.max(1, Math.min(pages, page));
  const start = size === 0 ? 0 : (current - 1) * size;
  const end = size === 0 ? total : Math.min(total, start + size);
  return { page: current, pages, start, end };
}

/**
 * O clique caiu na barra de rolagem do elemento? A barra fica fora da área útil (clientWidth e
 * clientHeight não a contam), à direita ou embaixo.
 */
export function onScrollbar(offsetX: number, offsetY: number, clientWidth: number, clientHeight: number): boolean {
  return (clientWidth > 0 && offsetX >= clientWidth) || (clientHeight > 0 && offsetY >= clientHeight);
}
