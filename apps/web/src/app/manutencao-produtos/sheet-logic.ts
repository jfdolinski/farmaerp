/**
 * Regras da planilha de manutenção de produtos: colunas, leitura do que foi digitado ou colado, travas,
 * desfazer/refazer e o que vai para a API. Sem React e sem imports de execução: os testes rodam direto
 * no Node (sheet-logic.test.mjs). Quem decide de verdade é o banco (app.save_product_sheet).
 */

/** Linha da planilha, como a API devolve. */
export interface SheetRow {
  id: string;
  version: number;
  code: number;
  name: string;
  manufacturer: string | null;
  linked: boolean;
  category_id: string | null;
  price_family_id: string | null;
  pricing_group_id: string | null;
  commission_group_id: string | null;
  purchase_group_id: string | null;
  kind: string;
  kind_locked: boolean;
  unit: string;
  fraction_quantity: number;
  sold_by_weight: boolean;
  uses_pmc: boolean;
  online_sale_blocked: boolean;
  own_ncm: string | null;
  own_cest: string | null;
  tax_origin: number | null;
  catalog_ncm: string | null;
  catalog_cest: string | null;
  catalog_tax_origin: number | null;
  barcode: string | null;
  barcode_count: number;
  price: number | null;
  status: string;
  stock: number | null;
  /** Vendido no período do filtro; só vem com ele. */
  sold?: number;
}

/** Campos editáveis, com o nome que a API espera em `changes`. */
export type Field =
  | "displayName"
  | "ownManufacturer"
  | "categoryId"
  | "priceFamilyId"
  | "pricingGroupId"
  | "commissionGroupId"
  | "purchaseGroupId"
  | "kind"
  | "unit"
  | "fractionQuantity"
  | "soldByWeight"
  | "usesPmc"
  | "onlineSaleBlocked"
  | "ownNcm"
  | "ownCest"
  | "taxOrigin"
  | "price"
  | "status";

export type Value = string | number | boolean | null;

export interface Option {
  value: string | number | boolean;
  label: string;
  /** Outros textos aceitos (a subcategoria sem o caminho, "S" para Sim). */
  aliases?: string[];
}
/** Valores das colunas de lista, por campo. */
export type Lists = Partial<Record<Field, Option[]>>;

/** O que a pessoa altera na rede (vem da API). */
export interface Can {
  manage: boolean;
  price: boolean;
  status: boolean;
  stock: boolean;
  /** Vê vendas: libera o filtro de vendas no período. */
  sales: boolean;
}

export interface Column {
  id: string;
  label: string;
  width: number;
  /** Sem campo, a coluna é só para consulta. */
  field?: Field;
  type?: "text" | "list" | "money" | "quantity" | "digits";
  required?: boolean;
  /** Tamanho máximo do texto, ou a quantidade exata de dígitos. */
  size?: number;
  /** Nome da ordem na API. */
  sort: string;
  numeric?: boolean;
  /** Começa oculta. */
  hidden?: boolean;
}

export const COLUMNS: Column[] = [
  { id: "name", label: "Nome", width: 340, field: "displayName", type: "text", required: true, size: 200, sort: "name" },
  { id: "code", label: "Código", width: 80, sort: "code", numeric: true },
  { id: "barcode", label: "Código de barras", width: 156, sort: "barcode" },
  { id: "manufacturer", label: "Fabricante", width: 180, field: "ownManufacturer", type: "text", size: 200, sort: "manufacturer" },
  { id: "category", label: "Subcategoria", width: 300, field: "categoryId", type: "list", sort: "category" },
  { id: "price", label: "Preço de venda", width: 118, field: "price", type: "money", required: true, sort: "price", numeric: true },
  { id: "status", label: "Status da rede", width: 150, field: "status", type: "list", required: true, sort: "status" },
  { id: "stock", label: "Estoque", width: 88, numeric: true, sort: "stock" },
  { id: "sold", label: "Vendido no período", width: 140, numeric: true, sort: "sold" },
  { id: "priceFamily", label: "Família de preço", width: 170, field: "priceFamilyId", type: "list", sort: "price_family" },
  { id: "pricingGroup", label: "Grupo de precificação", width: 170, field: "pricingGroupId", type: "list", sort: "pricing_group" },
  { id: "commissionGroup", label: "Grupo de comissão", width: 170, field: "commissionGroupId", type: "list", sort: "commission_group" },
  { id: "purchaseGroup", label: "Grupo de compra", width: 170, field: "purchaseGroupId", type: "list", sort: "purchase_group" },
  { id: "kind", label: "Tipo", width: 160, field: "kind", type: "list", required: true, sort: "kind" },
  { id: "unit", label: "Unidade", width: 90, field: "unit", type: "list", required: true, sort: "unit" },
  { id: "fraction", label: "Fracionamento", width: 112, field: "fractionQuantity", type: "quantity", required: true, numeric: true, sort: "fraction" },
  { id: "weight", label: "Vendido por peso", width: 130, field: "soldByWeight", type: "list", required: true, sort: "weight" },
  { id: "pmc", label: "Respeita PMC", width: 106, field: "usesPmc", type: "list", required: true, sort: "pmc" },
  { id: "online", label: "Bloquear venda online", width: 156, field: "onlineSaleBlocked", type: "list", required: true, sort: "online" },
  { id: "ncm", label: "NCM", width: 100, field: "ownNcm", type: "digits", size: 8, sort: "ncm" },
  { id: "cest", label: "CEST", width: 96, field: "ownCest", type: "digits", size: 7, sort: "cest" },
  { id: "origin", label: "Origem", width: 220, field: "taxOrigin", type: "list", sort: "origin" },
];
export const COLUMN_BY_FIELD = new Map(COLUMNS.filter((c) => c.field).map((c) => [c.field as Field, c]));

/** Produtos alterados por vez, como na API. */
export const MAX_PRODUCTS = 500;

export const YES_NO: Option[] = [
  { value: true, label: "Sim", aliases: ["S", "X", "1", "true", "verdadeiro"] },
  { value: false, label: "Não", aliases: ["N", "0", "false", "falso"] },
];

const BASE: Record<Field, (row: SheetRow) => Value> = {
  displayName: (row) => row.name,
  ownManufacturer: (row) => row.manufacturer,
  categoryId: (row) => row.category_id,
  priceFamilyId: (row) => row.price_family_id,
  pricingGroupId: (row) => row.pricing_group_id,
  commissionGroupId: (row) => row.commission_group_id,
  purchaseGroupId: (row) => row.purchase_group_id,
  kind: (row) => row.kind,
  unit: (row) => row.unit,
  fractionQuantity: (row) => row.fraction_quantity,
  soldByWeight: (row) => row.sold_by_weight,
  usesPmc: (row) => row.uses_pmc,
  onlineSaleBlocked: (row) => row.online_sale_blocked,
  ownNcm: (row) => row.own_ncm,
  ownCest: (row) => row.own_cest,
  taxOrigin: (row) => row.tax_origin,
  price: (row) => row.price,
  status: (row) => row.status,
};
export const baseValue = (row: SheetRow, field: Field): Value => BASE[field](row);

/** O que vem do Catálogo quando o produto não tem o próprio (na nota, NCM e CEST do Catálogo prevalecem). */
function catalogValue(row: SheetRow, field: Field): Value {
  if (field === "ownNcm") return row.catalog_ncm;
  if (field === "ownCest") return row.catalog_cest;
  if (field === "taxOrigin" && row.tax_origin === null) return row.catalog_tax_origin;
  return null;
}

// ---- Texto e valor ----------------------------------------------------------------

/** Sem acento, sem diferença de maiúscula e de espaços; "A > B" e "A › B" são o mesmo caminho. */
export const fold = (text: string) =>
  text
    .normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/\s*[›>]\s*/g, ">")
    .replace(/\s+/g, " ")
    .trim();

const clean = (text: string) => text.replace(/\s+/g, " ").trim();

/** Valor como aparece na célula. Número sem ponto de milhar, para o Excel ler de volta. */
export function formatValue(column: Column, value: Value, lists: Lists): string {
  if (value === null || !column.field) return "";
  if (column.type === "list") return lists[column.field]?.find((o) => o.value === value)?.label ?? "(não encontrado)";
  if (column.type === "money") {
    return Number(value).toLocaleString("pt-BR", { minimumFractionDigits: 2, maximumFractionDigits: 2, useGrouping: false });
  }
  if (column.type === "quantity") return Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3, useGrouping: false });
  return String(value);
}

/**
 * Número escrito em português: com vírgula, o ponto é milhar; sem vírgula, o ponto é decimal (a mesma
 * leitura de shell/decimal-field). null quando não é número ou tem casas demais.
 */
export function parseDecimal(text: string, places: number): number | null {
  const body = text.replace(/^R\$\s*/i, "").replace(/\s/g, "");
  let match: RegExpExecArray | null;
  let integer: string;
  let fraction: string;
  if (body.includes(",")) {
    match = /^(\d{1,3}(?:\.\d{3})+|\d*),(\d*)$/.exec(body);
    integer = match?.[1].replaceAll(".", "") ?? "";
  } else {
    match = /^(\d*)(?:\.(\d*))?$/.exec(body);
    integer = match?.[1] ?? "";
  }
  if (!match) return null;
  fraction = match[2] ?? "";
  if (integer === "" && fraction === "") return null;
  fraction = fraction.replace(/0+$/, "");
  return fraction.length > places ? null : Number(`${integer || "0"}.${fraction || "0"}`);
}

export type Parsed = { value: Value; error?: undefined } | { error: string };

/** Só valores cadastrados: primeiro o texto igual, depois sem acento, depois os outros nomes aceitos. */
function matchOption(options: Option[], text: string): Parsed {
  const exact = options.filter((o) => o.label === text);
  if (exact.length === 1) return { value: exact[0].value };
  const wanted = fold(text);
  for (const found of [options.filter((o) => fold(o.label) === wanted), options.filter((o) => o.aliases?.some((a) => fold(a) === wanted))]) {
    if (found.length === 1) return { value: found[0].value };
    if (found.length > 1) return { error: `Há mais de um cadastro para "${text}". Escolha na lista da célula.` };
  }
  return { error: `"${text}" não está cadastrado. Escolha um valor da lista.` };
}

/** Lê o que foi digitado ou colado numa célula editável. */
export function parseCell(column: Column, raw: string, lists: Lists): Parsed {
  const text = clean(raw);
  if (text === "") return column.required ? { error: `${column.label} não pode ficar vazio.` } : { value: null };
  switch (column.type) {
    case "list":
      return matchOption(lists[column.field as Field] ?? [], text);
    case "money": {
      const amount = parseDecimal(text, 2);
      if (amount === null) return { error: "Informe o preço com até 2 casas, como 12,90." };
      return amount > 0 && amount <= 9_999_999_999.99 ? { value: amount } : { error: "O preço precisa ser maior que zero." };
    }
    case "quantity": {
      const amount = parseDecimal(text, 3);
      if (amount === null) return { error: "Informe um número com até 3 casas, como 10 ou 0,5." };
      return amount > 0 && amount <= 9_999_999 ? { value: amount } : { error: "A quantidade precisa ser maior que zero e até 9.999.999." };
    }
    case "digits": {
      const digits = text.replace(/[.\-\s]/g, "");
      return /^\d+$/.test(digits) && digits.length === column.size
        ? { value: digits }
        : { error: `O ${column.label} tem ${column.size} números.` };
    }
    default: {
      // O banco grava o texto do cadastro em maiúscula.
      const upper = text.toUpperCase();
      return column.size && upper.length > column.size ? { error: `Use até ${column.size} letras.` } : { value: upper };
    }
  }
}

// ---- Travas -----------------------------------------------------------------------

/** Por que a célula não pode ser alterada; null quando pode. */
export function lockReason(row: SheetRow, column: Column, can: Can): string | null {
  switch (column.field) {
    case undefined:
      return "Esta coluna é só para consulta.";
    case "price":
      return can.price ? null : "Você não tem permissão para alterar o preço em todas as filiais.";
    case "status":
      if (!can.status) return "Você não tem permissão para alterar o status da rede.";
      return row.status === "inactive" ? "Produto inativo na rede: use Reativar, na tela do produto, que pede a senha." : null;
    case "usesPmc":
      return can.price || can.manage ? null : "Você não tem permissão para alterar este campo.";
    default:
  }
  if (!can.manage) return "Você não tem permissão para alterar o cadastro dos produtos.";
  if (column.field === "ownManufacturer" && row.linked) return "Produto vinculado ao Catálogo: o fabricante vem de lá.";
  if (column.field === "kind" && row.kind_locked) return "O tipo não muda mais: o produto já teve entrada, estoque ou venda.";
  if (column.field === "ownNcm" && row.catalog_ncm) return "O NCM deste produto vem do Catálogo.";
  if (column.field === "ownCest" && row.catalog_cest) return "O CEST deste produto vem do Catálogo.";
  return null;
}

// ---- Alterações -------------------------------------------------------------------

/** Alteração ainda não salva. Com erro, guarda o texto como foi digitado. */
export interface Edit {
  id: string;
  field: Field;
  text: string;
  value: Value;
  error?: string;
}
export const cellKey = (id: string, field: Field) => `${id}|${field}`;

interface Change {
  id: string;
  field: Field;
  before?: Edit;
  after?: Edit;
}
export interface Edits {
  cells: ReadonlyMap<string, Edit>;
  undo: Change[][];
  redo: Change[][];
}
export const NO_EDITS: Edits = { cells: new Map(), undo: [], redo: [] };

export const changedIds = (edits: Edits): string[] => [...new Set([...edits.cells.values()].map((edit) => edit.id))];

/** O que a célula mostra. `inherited`: não é do produto, vem do Catálogo. */
export function shownCell(row: SheetRow, column: Column, edits: Edits, lists: Lists): { text: string; edit?: Edit; inherited: boolean } {
  if (!column.field) {
    if (column.id === "code") return { text: String(row.code), inherited: false };
    if (column.id === "barcode") {
      const more = row.barcode_count > 1 ? ` +${row.barcode_count - 1}` : "";
      return { text: `${row.barcode ?? ""}${more}`.trim(), inherited: false };
    }
    const quantity = (column.id === "stock" ? row.stock : row.sold) ?? null;
    return { text: quantity === null ? "" : quantity.toLocaleString("pt-BR", { maximumFractionDigits: 3, useGrouping: false }), inherited: false };
  }
  const edit = edits.cells.get(cellKey(row.id, column.field));
  if (edit) return { text: edit.text, edit, inherited: false };
  const fromCatalog = catalogValue(row, column.field);
  if (fromCatalog !== null) return { text: formatValue(column, fromCatalog, lists), inherited: true };
  return { text: formatValue(column, baseValue(row, column.field), lists), inherited: false };
}

export interface CellInput {
  row: SheetRow;
  column: Column;
  text: string;
}
export interface Applied {
  edits: Edits;
  changed: number;
  /** Células travadas que receberiam outro valor. */
  locked: number;
  /** Células que ficaram com erro. */
  invalid: number;
  /** Passaria do limite de produtos por vez: nada foi alterado. */
  refused: boolean;
}

/** Aplica valores como um único passo de desfazer. Célula travada é pulada, e valor igual não conta. */
export function applyCells(edits: Edits, inputs: CellInput[], lists: Lists, can: Can): Applied {
  const cells = new Map(edits.cells);
  const step: Change[] = [];
  let locked = 0;
  let invalid = 0;
  for (const { row, column, text } of inputs) {
    const shown = shownCell(row, column, edits, lists);
    if (clean(text) === clean(shown.text)) continue;
    if (lockReason(row, column, can) !== null) {
      locked += 1;
      continue;
    }
    const field = column.field as Field;
    const key = cellKey(row.id, field);
    const before = cells.get(key);
    // Apagar o que ainda não tinha valor (produto sem preço) só volta ao que era.
    const parsed: Parsed = clean(text) === "" && baseValue(row, field) === null ? { value: null } : parseCell(column, text, lists);
    let after: Edit | undefined;
    if (parsed.error !== undefined) {
      after = { id: row.id, field, text: clean(text), value: null, error: parsed.error };
      invalid += 1;
    } else if (parsed.value !== baseValue(row, field)) {
      after = { id: row.id, field, text: formatValue(column, parsed.value, lists), value: parsed.value };
    }
    if (before === after || (before && after && before.text === after.text && before.error === after.error)) continue;
    if (after) cells.set(key, after);
    else cells.delete(key);
    step.push({ id: row.id, field, before, after });
  }
  const result = { edits, changed: 0, locked, invalid: 0, refused: false };
  if (step.length === 0) return result;
  const next: Edits = { cells, undo: [...edits.undo, step], redo: [] };
  if (changedIds(next).length > MAX_PRODUCTS) return { ...result, refused: true };
  return { edits: next, changed: step.length, locked, invalid, refused: false };
}

/** Desfaz (ou refaz) o último passo. */
export function replay(edits: Edits, direction: "undo" | "redo"): Edits {
  const from = edits[direction];
  const step = from.at(-1);
  if (!step) return edits;
  const cells = new Map(edits.cells);
  for (const change of direction === "undo" ? [...step].reverse() : step) {
    const target = direction === "undo" ? change.before : change.after;
    if (target) cells.set(cellKey(change.id, change.field), target);
    else cells.delete(cellKey(change.id, change.field));
  }
  const rest = from.slice(0, -1);
  return direction === "undo"
    ? { cells, undo: rest, redo: [...edits.redo, step] }
    : { cells, undo: [...edits.undo, step], redo: rest };
}

/** Tira as mudanças destes produtos (dá para desfazer). */
export function discardProducts(edits: Edits, ids: ReadonlySet<string>): Edits {
  const cells = new Map(edits.cells);
  const step: Change[] = [];
  for (const [key, edit] of edits.cells) {
    if (!ids.has(edit.id)) continue;
    cells.delete(key);
    step.push({ id: edit.id, field: edit.field, before: edit });
  }
  return step.length === 0 ? edits : { cells, undo: [...edits.undo, step], redo: [] };
}

/**
 * Os produtos foram lidos de novo (outra pessoa mudou): a mudança que ficou igual ao que já está gravado
 * sai. O histórico de desfazer é refeito, porque apontava para os dados antigos.
 */
export function rebase(edits: Edits, fresh: ReadonlyMap<string, SheetRow>): Edits {
  const cells = new Map(
    [...edits.cells].filter(([, edit]) => {
      const row = fresh.get(edit.id);
      return !row || edit.error !== undefined || edit.value !== baseValue(row, edit.field);
    }),
  );
  return { cells, undo: [], redo: [] };
}

/** Sugestão depois de mudar uma célula: pôr o mesmo valor nas outras linhas da lista. */
export interface Offer {
  column: Column;
  text: string;
}
/** Um nome igual para todos os produtos nunca é o que se quer, e apagar em massa se faz com Delete. */
export const offerFor = (column: Column, text: string): Offer | null =>
  !column.field || column.field === "displayName" || text === "" ? null : { column, text };

/** Quem recebe o valor: todas as linhas ou só as que mostram a coluna vazia. */
export const fillInputs = (rows: SheetRow[], { column, text }: Offer, onlyEmpty: boolean, edits: Edits, lists: Lists): CellInput[] =>
  rows.filter((row) => !onlyEmpty || shownCell(row, column, edits, lists).text === "").map((row) => ({ row, column, text }));

// ---- Filtros ----------------------------------------------------------------------

export interface Filters {
  q: string;
  filial: string;
  fabricante: string;
  departamento: string;
  categoria: string;
  subcategoria: string;
  tipo: string;
  situacao: string;
  curva: string;
  cadastro_de: string;
  cadastro_ate: string;
  atualizacao_de: string;
  atualizacao_ate: string;
  vendas_de: string;
  vendas_ate: string;
  /** "sem": o que não vendeu no período; senão, o que vendeu. */
  vendas: string;
}
export const NO_FILTERS: Filters = {
  q: "",
  filial: "",
  fabricante: "",
  departamento: "",
  categoria: "",
  subcategoria: "",
  tipo: "",
  situacao: "",
  curva: "",
  cadastro_de: "",
  cadastro_ate: "",
  atualizacao_de: "",
  atualizacao_ate: "",
  vendas_de: "",
  vendas_ate: "",
  vendas: "",
};

/** Troca um filtro; mudar o departamento ou a categoria solta o que estava abaixo. */
export function changeFilter(filters: Filters, key: keyof Filters, value: string): Filters {
  const next = { ...filters, [key]: value };
  if (key === "departamento") next.categoria = "";
  if (key === "departamento" || key === "categoria") next.subcategoria = "";
  return next;
}

export const bySales = (filters: Filters) => filters.vendas_de !== "" || filters.vendas_ate !== "";

/** Pedido à API. O departamento leva o nível mais fundo escolhido, e "sem venda" só vale com o período. */
export function filterQuery(filters: Filters, sort: { id: string; desc: boolean }): string {
  const { categoria, subcategoria, ...sent } = filters;
  sent.departamento = subcategoria || categoria || filters.departamento;
  if (!bySales(filters)) sent.vendas = "";
  const params = new URLSearchParams();
  for (const [key, value] of Object.entries(sent)) if (value) params.set(key, value);
  // A ordem pelo vendido só existe com o período.
  params.set("ordem", sort.id === "sold" && !bySales(filters) ? "name" : sort.id);
  if (sort.desc) params.set("desc", "1");
  return params.toString();
}

/** Período com as datas trocadas, para avisar em vez de só não achar nada. */
export const invertedPeriod = (filters: Filters): string | null =>
  (
    [
      ["cadastro", filters.cadastro_de, filters.cadastro_ate],
      ["atualização", filters.atualizacao_de, filters.atualizacao_ate],
      ["vendas", filters.vendas_de, filters.vendas_ate],
    ] as const
  ).find(([, from, to]) => from !== "" && to !== "" && from > to)?.[0] ?? null;

/** Quantidades de linhas por vez na grade; 0 é a lista inteira, rolando. */
export const PAGE_SIZES = [0, 50, 100, 200, 500];

/** O pedaço da lista que a grade mostra: primeira linha, quantas e em que página de quantas. */
export function gridWindow(total: number, size: number, page: number) {
  if (size === 0) return { base: 0, count: total, page: 0, pages: 1 };
  const pages = Math.max(Math.ceil(total / size), 1);
  const shown = Math.min(Math.max(page, 0), pages - 1);
  return { base: shown * size, count: Math.min(size, Math.max(total - shown * size, 0)), page: shown, pages };
}

// ---- Seleção, copiar e colar ------------------------------------------------------

export interface Cell {
  r: number;
  c: number;
}
export interface Range {
  r1: number;
  r2: number;
  c1: number;
  c2: number;
}
export const rangeOf = (a: Cell, b: Cell): Range => ({
  r1: Math.min(a.r, b.r),
  r2: Math.max(a.r, b.r),
  c1: Math.min(a.c, b.c),
  c2: Math.max(a.c, b.c),
});

/** Texto do Excel (tabulação entre colunas, aspas quando a célula tem quebra de linha ou aspas). */
export function parseClipboard(raw: string): string[][] {
  const text = raw.replace(/\r\n?/g, "\n").replace(/\n$/, "");
  const lines: string[][] = [[]];
  let at = 0;
  while (at <= text.length) {
    let cell = "";
    const quoted = text[at] === '"' ? /^"((?:[^"]|"")*)"(?=\t|\n|$)/.exec(text.slice(at)) : null;
    if (quoted) {
      cell = quoted[1].replaceAll('""', '"');
      at += quoted[0].length;
    } else {
      const end = /[\t\n]/.exec(text.slice(at));
      const stop = end ? at + end.index : text.length;
      cell = text.slice(at, stop);
      at = stop;
    }
    lines[lines.length - 1].push(cell);
    if (text[at] === "\n") lines.push([]);
    at += 1;
  }
  return lines;
}

/** Linhas copiadas, no formato que o Excel cola. */
export const toClipboard = (lines: string[][]): string =>
  lines.map((line) => line.map((cell) => (/["\t\n]/.test(cell) ? `"${cell.replaceAll('"', '""')}"` : cell)).join("\t")).join("\r\n");

export interface PastePlan {
  range: Range;
  /** Texto de cada célula do intervalo. */
  at: (r: number, c: number) => string;
  /** Linhas copiadas que passaram do fim da lista. */
  dropped: number;
}

/**
 * Onde o texto colado cai. Um valor só preenche a seleção toda; um bloco se repete quando a seleção é
 * múltipla dele (como no Excel); senão, cola a partir do canto da seleção.
 */
export function planPaste(grid: string[][], selection: Range, rowCount: number, columnCount: number): PastePlan | null {
  const height = grid.length;
  const width = Math.max(0, ...grid.map((line) => line.length));
  if (height === 0 || width === 0 || rowCount === 0) return null;
  const selectedRows = selection.r2 - selection.r1 + 1;
  const selectedColumns = selection.c2 - selection.c1 + 1;
  const rows = selectedRows % height === 0 ? selectedRows : height;
  const columns = selectedColumns % width === 0 ? selectedColumns : width;
  const range = {
    r1: selection.r1,
    r2: Math.min(selection.r1 + rows, rowCount) - 1,
    c1: selection.c1,
    c2: Math.min(selection.c1 + columns, columnCount) - 1,
  };
  return {
    range,
    at: (r, c) => grid[(r - range.r1) % height][(c - range.c1) % width] ?? "",
    dropped: rows - (range.r2 - range.r1 + 1),
  };
}

// ---- Salvar -----------------------------------------------------------------------

export interface SaveItem {
  id: string;
  version: string;
  changes: Partial<Record<Field, Value>>;
  /** Preço e status que a tela mostrava: se outra pessoa mudou, o banco recusa. */
  was: { price: number | null; status: string };
}

/** Só os campos alterados, com a versão que a tela mostrava. */
export function buildItems(edits: Edits, rows: ReadonlyMap<string, SheetRow>): SaveItem[] {
  const items = new Map<string, SaveItem>();
  for (const edit of edits.cells.values()) {
    const row = rows.get(edit.id);
    if (!row || edit.error !== undefined) continue;
    const item = items.get(edit.id) ?? {
      id: edit.id,
      version: String(row.version),
      changes: {},
      was: { price: row.price, status: row.status },
    };
    item.changes[edit.field] = edit.value;
    items.set(edit.id, item);
  }
  return [...items.values()];
}

/** Resumo de antes de salvar: quantos produtos, por coluna, e o preço e o status do antigo para o novo. */
export function summarize(edits: Edits, rows: ReadonlyMap<string, SheetRow>, lists: Lists) {
  const columns = COLUMNS.filter((c) => c.field)
    .map((column) => ({ label: column.label, count: [...edits.cells.values()].filter((e) => e.field === column.field).length }))
    .filter((c) => c.count > 0);
  const moves = (field: Field) =>
    [...edits.cells.values()].flatMap((edit) => {
      const row = rows.get(edit.id);
      const column = COLUMN_BY_FIELD.get(field) as Column;
      if (!row || edit.field !== field) return [];
      return [{ id: row.id, name: row.name, from: formatValue(column, baseValue(row, field), lists) || "Sem preço", to: edit.text }];
    });
  return { products: changedIds(edits).length, columns, prices: moves("price"), statuses: moves("status") };
}

/** Erro devolvido pela API: sem campo, é do produto inteiro. */
export interface SaveError {
  product_id: string;
  field: Field | null;
  code: string;
  message: string;
  action: string;
}
export const errorKey = (id: string, field: Field | null) => `${id}|${field ?? ""}`;

// ---- Preferências -----------------------------------------------------------------

/** Colunas ocultas, larguras e linhas por vez, por pessoa, no navegador. */
export interface SheetPrefs {
  hidden: string[];
  widths: Record<string, number>;
  rows: number;
}
export const MIN_WIDTH = 50;
export const MAX_WIDTH = 900;

/** Lê o guardado; o que estiver estragado vale o padrão. O nome não some: é ele que diz qual é o produto. */
export function parseSheetPrefs(raw: string | null): SheetPrefs {
  const base: SheetPrefs = { hidden: COLUMNS.filter((c) => c.hidden).map((c) => c.id), widths: {}, rows: 0 };
  if (!raw) return base;
  try {
    const data = JSON.parse(raw) as { hidden?: unknown; widths?: unknown; rows?: unknown } | null;
    const ids = new Set(COLUMNS.map((c) => c.id));
    const hidden = Array.isArray(data?.hidden) ? data.hidden.filter((id): id is string => ids.has(id as string) && id !== "name") : base.hidden;
    const widths: Record<string, number> = {};
    if (typeof data?.widths === "object" && data.widths !== null) {
      for (const [id, width] of Object.entries(data.widths)) {
        if (ids.has(id) && typeof width === "number" && Number.isFinite(width)) widths[id] = clampWidth(width);
      }
    }
    return { hidden, widths, rows: PAGE_SIZES.includes(data?.rows as number) ? (data?.rows as number) : 0 };
  } catch {
    return base;
  }
}
export const clampWidth = (width: number) => Math.round(Math.min(Math.max(width, MIN_WIDTH), MAX_WIDTH));

/** Caminho da subcategoria: "Departamento › Categoria › Subcategoria". Colar só o último nome também casa. */
export function subcategoryOptions(categories: { id: string; parent_id: string | null; level: number; name: string }[]): Option[] {
  const byId = new Map(categories.map((category) => [category.id, category]));
  const path = (id: string | null): string[] => {
    const category = id ? byId.get(id) : undefined;
    return category ? [...path(category.parent_id), category.name] : [];
  };
  return categories
    .filter((category) => category.level === 3)
    .map((category) => ({ value: category.id, label: path(category.id).join(" › "), aliases: [category.name] }))
    .sort((a, b) => a.label.localeCompare(b.label, "pt-BR"));
}
