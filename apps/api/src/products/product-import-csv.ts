/**
 * Planilha de cadastro de produtos (CSV), primeiro modelo: código anterior, código de barras,
 * descrição, departamento, fabricante, preço de custo, margem (markup) e preço de venda. Aceita ";",
 * "," ou tabulação, cabeçalho em qualquer ordem (sem ele, vale a ordem do modelo) e número no formato
 * brasileiro (R$ 1.234,56, 40%). O que não dá para entender segue como veio: o banco recusa a linha
 * com o motivo. Célula com \\N ou NULL (exportação de banco de dados) vale como vazia.
 */
export interface ProductImportRow {
  line: number;
  legacy_code: string;
  barcode: string;
  name: string;
  department: string;
  manufacturer: string;
  cost: string;
  markup: string;
  price: string;
}

type Field = keyof Omit<ProductImportRow, 'line'>;

export const MAX_ROWS = 20_000;
export const MODEL_COLUMNS: Field[] = ['legacy_code', 'barcode', 'name', 'department', 'manufacturer', 'cost', 'markup', 'price'];
export const MODEL_CSV =
  'Código anterior;Código de barras;Descrição;Departamento;Fabricante;Preço de custo;Margem (markup %);Preço de venda\r\n' +
  '1001;7891234567895;Dipirona 500mg 10 comprimidos;Medicamentos;Laboratório Exemplo;4,50;100;9,00\r\n' +
  '1002;;Sabonete neutro 90g;Higiene;Indústria Exemplo;2,10;60;\r\n';

const HEADERS: Record<string, Field> = {
  'codigo anterior': 'legacy_code', codigo: 'legacy_code', cod: 'legacy_code', 'codigo interno': 'legacy_code', 'cod interno': 'legacy_code',
  'codigo do produto': 'legacy_code', 'codigo antigo': 'legacy_code',
  'codigo de barras': 'barcode', 'cod barras': 'barcode', barras: 'barcode', ean: 'barcode', gtin: 'barcode',
  descricao: 'name', nome: 'name', produto: 'name',
  departamento: 'department', depto: 'department', grupo: 'department', secao: 'department',
  fabricante: 'manufacturer', laboratorio: 'manufacturer', marca: 'manufacturer',
  'preco de custo': 'cost', custo: 'cost', 'preco custo': 'cost',
  margem: 'markup', markup: 'markup', 'margem de lucro': 'markup', 'margem markup': 'markup', 'margem de lucro markup': 'markup',
  'preco de venda': 'price', preco: 'price', venda: 'price', 'preco venda': 'price',
};

/** "Margem (markup %)" → "margem markup": sem acento, sem pontuação, minúsculo. */
function headerKey(cell: string): string {
  return cell.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
}

/**
 * Palavra que decide a coluna quando o título não é um dos conhecidos: título com a acentuação
 * quebrada ("PreÃ§o de venda", "c?digo de barras") ou escrito de outro jeito. A ordem importa:
 * "margem (markup %) e preço de venda" é a margem.
 */
const KEYWORDS: [RegExp, Field][] = [
  [/markup|margem/, 'markup'],
  [/barra|\bean\b|gtin/, 'barcode'],
  [/anterior|antigo|interno/, 'legacy_code'],
  [/custo|compra/, 'cost'],
  [/venda/, 'price'],
  [/descri|\bnome\b/, 'name'],
  [/depart|secao|\bgrupo\b/, 'department'],
  [/fabric|laborat|\bmarca\b/, 'manufacturer'],
  [/^c.{0,3}d(igo)?$/, 'legacy_code'],
];

function headerField(cell: string): Field | null {
  const key = headerKey(cell);
  if (key === '') return null;
  return HEADERS[key] ?? KEYWORDS.find(([pattern]) => pattern.test(key))?.[1] ?? null;
}

/** Marcas de "sem valor" das exportações de banco de dados. */
const EMPTY_MARKS = new Set(['\\n', 'null', '(null)', '#n/d', '#n/a']);
const clean = (cell: string): string => (EMPTY_MARKS.has(cell.toLowerCase()) ? '' : cell);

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

/** "R$ 1.234,56" → 1234.56; "40%" → 40; "12,5" → 12.5; 1234.5 fica; o resto segue como veio. */
export function normalizeNumber(value: string): string {
  const text = value.replace(/R\$|%|\s/gi, '');
  if (/^-?\d{1,3}(\.\d{3})+(,\d+)?$/.test(text) || /^-?\d+,\d+$/.test(text)) return text.replace(/\./g, '').replace(',', '.');
  return text;
}

/** As linhas da planilha e se a primeira era o cabeçalho (quem envia em partes repete o cabeçalho em cada uma). */
export function readProductImportCsv(content: string): { rows: ProductImportRow[]; header: boolean } {
  const lines = content.replace(/^﻿/, '').split(/\r\n|\n|\r/);
  const firstIndex = lines.findIndex((line) => line.trim() !== '');
  if (firstIndex < 0) return { rows: [], header: false };
  const first = lines[firstIndex];
  const separator = first.includes(';') ? ';' : first.includes('\t') ? '\t' : ',';
  let columns: (Field | null)[] = MODEL_COLUMNS;
  let start = firstIndex;
  const firstCells = splitLine(first, separator);
  const mapped = firstCells.map(headerField);
  // Cabeçalho: ao menos duas colunas reconhecidas pelo nome e nenhuma célula com número.
  if (mapped.filter((field) => field !== null).length >= 2 && !firstCells.some((cell) => /^[\d.,\s]+%?$/.test(cell))) {
    // Duas colunas com o mesmo sentido: vale a primeira.
    columns = mapped.map((field, index) => (field !== null && mapped.indexOf(field) !== index ? null : field));
    start = firstIndex + 1;
  }
  const rows: ProductImportRow[] = [];
  for (let index = start; index < lines.length; index += 1) {
    if (lines[index].trim() === '') continue;
    const cells = splitLine(lines[index], separator);
    if (cells.every((cell) => cell === '')) continue;
    const value = (field: Field) => {
      const position = columns.indexOf(field);
      return position < 0 ? '' : clean(cells[position] ?? '');
    };
    rows.push({
      line: index + 1,
      legacy_code: value('legacy_code'),
      barcode: value('barcode').replace(/\s/g, ''),
      name: value('name'),
      department: value('department'),
      manufacturer: value('manufacturer'),
      cost: normalizeNumber(value('cost')),
      markup: normalizeNumber(value('markup')),
      price: normalizeNumber(value('price')),
    });
  }
  return { rows, header: start > firstIndex };
}

export function parseProductImportCsv(content: string): ProductImportRow[] {
  return readProductImportCsv(content).rows;
}
