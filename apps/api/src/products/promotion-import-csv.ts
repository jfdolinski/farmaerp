/**
 * Planilha de promoções (CSV): código de barras, nome do produto, valor da promoção, data de início e
 * data final. Os títulos do modelo são codigo_barras, nome_produto, vlr_promocao, data_inicio e
 * data_final; aceita também os mesmos nomes escritos de outro jeito ("Código de barras", "Data
 * final"), em qualquer ordem (sem cabeçalho, vale a ordem do modelo). Separador ";", "," ou
 * tabulação. Valor no formato brasileiro (R$ 12,90) e data em dd/mm/aaaa (ou aaaa-mm-dd). O que
 * não dá para entender segue como veio: o banco recusa a linha com o motivo.
 */
import { normalizeNumber } from './product-import-csv.js';

export interface PromotionImportRow {
  line: number;
  barcode: string;
  name: string;
  price: string;
  start: string;
  end: string;
}

type Field = keyof Omit<PromotionImportRow, 'line'>;

export const MAX_PROMOTION_ROWS = 5_000;
export const PROMOTION_COLUMNS: Field[] = ['barcode', 'name', 'price', 'start', 'end'];
export const PROMOTION_MODEL_CSV =
  'codigo_barras;nome_produto;vlr_promocao;data_inicio;data_final\r\n' +
  '7891234567895;Dipirona 500mg 10 comprimidos;7,90;01/12/2026;31/12/2026\r\n';

const HEADERS: Record<string, Field> = {
  'codigo barras': 'barcode', 'codigo de barras': 'barcode', 'cod barras': 'barcode', barras: 'barcode', ean: 'barcode', gtin: 'barcode',
  'nome produto': 'name', 'nome do produto': 'name', nome: 'name', produto: 'name', descricao: 'name',
  'vlr promocao': 'price', 'valor promocao': 'price', 'valor da promocao': 'price', 'preco promocao': 'price',
  'preco promocional': 'price', promocao: 'price', valor: 'price', preco: 'price',
  'data inicio': 'start', 'data de inicio': 'start', inicio: 'start', 'data inicial': 'start',
  'data final': 'end', 'data fim': 'end', 'data de fim': 'end', fim: 'end', final: 'end', 'data termino': 'end',
};

/** "Data de início" → "data de inicio"; "vlr_promocao" → "vlr promocao". */
function headerKey(cell: string): string {
  return cell.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
}

/** Título fora da lista (acentuação quebrada, outro jeito de escrever): decide por uma palavra. */
const KEYWORDS: [RegExp, Field][] = [
  [/barra|\bean\b|gtin/, 'barcode'],
  [/inic/, 'start'],
  [/\bfi(m|nal)\b|termin/, 'end'],
  [/vlr|valor|preco|promo/, 'price'],
  [/nome|produto|descri/, 'name'],
];

function headerField(cell: string): Field | null {
  const key = headerKey(cell);
  if (key === '') return null;
  return HEADERS[key] ?? KEYWORDS.find(([pattern]) => pattern.test(key))?.[1] ?? null;
}

function splitLine(line: string, separator: string): string[] {
  const cells: string[] = [];
  let current = '';
  let quoted = false;
  for (let i = 0; i < line.length; i += 1) {
    const char = line[i];
    if (quoted) {
      if (char === '"' && line[i + 1] === '"') {
        current += '"';
        i += 1;
      } else if (char === '"') {
        quoted = false;
      } else {
        current += char;
      }
    } else if (char === '"') {
      quoted = true;
    } else if (char === separator) {
      cells.push(current.trim());
      current = '';
    } else {
      current += char;
    }
  }
  cells.push(current.trim());
  return cells;
}

/**
 * "15/12/2026", "5/1/2026" ou "15-12-2026" (com ou sem hora, como o Excel às vezes salva) →
 * "2026-12-15". "2026-12-15" fica. O resto segue como veio (o banco recusa a linha).
 */
export function normalizeDate(value: string): string {
  const text = value.trim().replace(/[ T]\d{1,2}:\d{2}(:\d{2})?$/, '');
  const brazilian = /^(\d{1,2})[/.-](\d{1,2})[/.-](\d{4})$/.exec(text);
  if (brazilian) return `${brazilian[3]}-${brazilian[2].padStart(2, '0')}-${brazilian[1].padStart(2, '0')}`;
  if (/^\d{4}-\d{2}-\d{2}$/.test(text)) return text;
  return value.trim();
}

/** As linhas da planilha e se a primeira era o cabeçalho. */
export function readPromotionImportCsv(content: string): { rows: PromotionImportRow[]; header: boolean } {
  const lines = content.replace(/^﻿/, '').split(/\r\n|\n|\r/);
  const firstIndex = lines.findIndex((line) => line.trim() !== '');
  if (firstIndex < 0) return { rows: [], header: false };
  const first = lines[firstIndex];
  const separator = first.includes(';') ? ';' : first.includes('\t') ? '\t' : ',';
  let columns: (Field | null)[] = PROMOTION_COLUMNS;
  let start = firstIndex;
  const firstCells = splitLine(first, separator);
  const mapped = firstCells.map(headerField);
  // Cabeçalho: ao menos duas colunas reconhecidas pelo nome e nenhuma célula só com número.
  if (mapped.filter((field) => field !== null).length >= 2 && !firstCells.some((cell) => /^[\d.,\s]+$/.test(cell))) {
    columns = mapped.map((field, index) => (field !== null && mapped.indexOf(field) !== index ? null : field));
    start = firstIndex + 1;
  }
  const rows: PromotionImportRow[] = [];
  for (let index = start; index < lines.length; index += 1) {
    if (lines[index].trim() === '') continue;
    const cells = splitLine(lines[index], separator);
    if (cells.every((cell) => cell === '')) continue;
    const value = (field: Field) => {
      const position = columns.indexOf(field);
      return position < 0 ? '' : (cells[position] ?? '');
    };
    rows.push({
      line: index + 1,
      barcode: value('barcode').replace(/\s/g, ''),
      name: value('name').slice(0, 200),
      price: normalizeNumber(value('price')),
      start: normalizeDate(value('start')),
      end: normalizeDate(value('end')),
    });
  }
  return { rows, header: start > firstIndex };
}
