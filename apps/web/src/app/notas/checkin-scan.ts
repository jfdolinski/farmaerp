/** Lógica do leitor da conferência (sem tela): achar o item pelo código de barras e filtrar a lista. */

export interface ScanItem {
  item_id: string;
  item_number: number;
  description: string;
  supplier_code: string;
  barcode: string | null;
  unit: string;
  product_name?: string;
  barcodes?: string[];
}

/** Só números, com 8 a 14 dígitos: é leitura de código de barras (EAN/GTIN). */
export function looksLikeBarcode(text: string): boolean {
  return /^\d{8,14}$/.test(text.trim());
}

/**
 * O item do código lido: o código da nota (cEAN) ou um código do produto. Com o mesmo código em
 * mais de um item, vale o primeiro ainda não contado (senão, o primeiro).
 */
export function itemForBarcode<T extends ScanItem>(items: T[], code: string, counted: (item: T) => number): T | null {
  const value = code.trim();
  if (!value) return null;
  const matches = items.filter((item) => item.barcode === value || (item.barcodes ?? []).includes(value));
  if (matches.length === 0) return null;
  return matches.find((item) => counted(item) === 0) ?? matches[0];
}

/** Filtra por qualquer coluna (item, produto, descrição, código do fornecedor, código de barras e unidade). */
export function filterItems<T extends ScanItem>(items: T[], text: string): T[] {
  const words = text.toLowerCase().split(/\s+/).filter(Boolean);
  if (words.length === 0) return items;
  return items.filter((item) => {
    const haystack = [
      String(item.item_number), item.product_name ?? "", item.description, item.supplier_code, item.barcode ?? "",
      ...(item.barcodes ?? []), item.unit,
    ].join(" ").toLowerCase();
    return words.every((word) => haystack.includes(word));
  });
}

/** Número digitado no jeito brasileiro (1.234,5) ou com ponto; inválido vira NaN. */
export function parseQuantity(raw: string): number {
  const text = raw.trim();
  if (!text) return NaN;
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,8}(\.\d{1,3})?$/.test(normalized) ? Number(normalized) : NaN;
}

/** Soma 1 ao contado (vazio conta como zero) e devolve no formato da tela. */
export function plusOne(raw: string): string {
  const current = parseQuantity(raw);
  const next = (Number.isNaN(current) ? 0 : current) + 1;
  return Number.isInteger(next) ? String(next) : String(Math.round(next * 1000) / 1000).replace(".", ",");
}

/** Quantidade sugerida no formato do campo: vírgula decimal, sem milhar, até 3 casas. */
export function quantityField(value: number): string {
  return String(Math.round(value * 1000) / 1000).replace(".", ",");
}

/**
 * Abaixo, confere ou passou contra a quantidade sugerida. Quem recebe a sugestão pode ver a nota,
 * então a comparação é feita na tela. Sem sugestão ou com valor inválido: nada.
 */
export function statusAgainst(raw: string, expected: number | undefined): "under" | "match" | "over" | undefined {
  const value = parseQuantity(raw);
  if (Number.isNaN(value) || expected === undefined) return undefined;
  return value < expected ? "under" : value > expected ? "over" : "match";
}

/**
 * Sugestão refeita (o fracionamento mudou): o campo que ainda estava com a sugestão antiga recebe a
 * nova; o que o usuário mudou fica como está.
 */
export function refreshSuggested(
  counts: Record<string, string>,
  previous: Record<string, number>,
  next: Record<string, number>,
): Record<string, string> {
  const result = { ...counts };
  for (const [id, value] of Object.entries(next)) {
    const old = previous[id];
    if (result[id] === undefined || (old !== undefined && result[id] === quantityField(old))) result[id] = quantityField(value);
  }
  return result;
}

