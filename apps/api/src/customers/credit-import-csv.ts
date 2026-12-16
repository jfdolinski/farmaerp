/**
 * Arquivo do crediário de outro sistema (contas a receber em aberto), detalhado: uma linha por
 * produto de cada nota, separado por ";", com a linha de títulos:
 *   cnpj_filial;clientes_id;nome;cpf;data_nasc;data_emissao;codigo_produto;quantidade_produto;
 *   valor_unitario;valor_total;numero_nota_fiscal;data_vencimento
 * Colunas a mais (vazias na exportação) são ignoradas. Números no formato brasileiro (13,5), datas
 * dd/mm/aaaa (a emissão pode trazer a hora) e o nascimento aaaa-mm-dd ou dd/mm/aaaa.
 * O que não dá para entender vira erro FA341 com a linha; as regras (cliente, nota, crediário)
 * ficam no banco.
 */
export interface CreditImportRow {
  line: number;
  branch_cnpj: string;
  customer_code: string;
  name: string;
  document: string;
  birth_date: string | null;
  issued_at: string;
  product_code: string;
  quantity: string;
  unit_price: string;
  total: string;
  note: string;
  due_date: string;
}

export const MAX_ROWS = 20_000;

const COLUMNS = {
  branch_cnpj: 'cnpj_filial',
  customer_code: 'clientes_id',
  name: 'nome',
  document: 'cpf',
  birth_date: 'data_nasc',
  issued_at: 'data_emissao',
  product_code: 'codigo_produto',
  quantity: 'quantidade_produto',
  unit_price: 'valor_unitario',
  total: 'valor_total',
  note: 'numero_nota_fiscal',
  due_date: 'data_vencimento',
} as const;

type Column = keyof typeof COLUMNS;

/** Linha que não deu para ler: o número dela (1 = títulos) e a coluna. */
export class CreditImportFormatError extends Error {
  constructor(
    readonly line: number,
    readonly column: string,
  ) {
    super(`Linha ${line}, coluna ${column}.`);
  }
}

/** "13,5" ou "1.234,56" → "1234.56"; vazio ou fora do formato, null. */
function decimal(value: string): string | null {
  const text = value.trim().replace(/\./g, '').replace(',', '.');
  return /^\d+(\.\d+)?$/.test(text) ? text : null;
}

/** "25/01/2023" ou "2023-01-25" → "2023-01-25", conferindo o dia. */
function day(value: string): string | null {
  const text = value.trim().slice(0, 10);
  const br = /^(\d{2})\/(\d{2})\/(\d{4})$/.exec(text);
  const iso = br ? `${br[3]}-${br[2]}-${br[1]}` : text;
  if (!/^\d{4}-\d{2}-\d{2}$/.test(iso)) return null;
  return new Date(`${iso}T12:00:00Z`).toISOString().slice(0, 10) === iso ? iso : null;
}

/** "25/01/2023 14:30" → "2023-01-25T14:30:00-03:00" (horário de Brasília); sem hora, meia-noite. */
function moment(value: string): string | null {
  const date = day(value);
  if (!date) return null;
  const time = /\s(\d{2}):(\d{2})/.exec(value.trim());
  if (time && (Number(time[1]) > 23 || Number(time[2]) > 59)) return null;
  return `${date}T${time ? `${time[1]}:${time[2]}` : '00:00'}:00-03:00`;
}

export function readCreditImportCsv(text: string): CreditImportRow[] {
  const lines = text.replace(/^﻿/, '').split(/\r?\n/);
  const titles = (lines[0] ?? '').split(';').map((cell) => cell.trim().toLowerCase());
  const index = {} as Record<Column, number>;
  for (const [field, title] of Object.entries(COLUMNS) as [Column, string][]) {
    const position = titles.indexOf(title);
    if (position < 0) throw new CreditImportFormatError(1, title);
    index[field] = position;
  }

  const rows: CreditImportRow[] = [];
  for (let i = 1; i < lines.length; i += 1) {
    if (lines[i].replace(/;/g, '').trim() === '') continue;
    const cells = lines[i].split(';');
    const cell = (field: Column) => (cells[index[field]] ?? '').trim();
    const need = (field: Column, value: string | null) => {
      if (value === null || value === '') throw new CreditImportFormatError(i + 1, COLUMNS[field]);
      return value;
    };
    // O sistema anterior grava "1899-12-30" (data zero) quando não tem o nascimento.
    const birth = cell('birth_date');
    const birthDate = birth === '' ? null : day(birth);
    rows.push({
      line: i + 1,
      branch_cnpj: need('branch_cnpj', cell('branch_cnpj')),
      customer_code: need('customer_code', cell('customer_code')),
      name: need('name', cell('name')),
      document: cell('document'),
      birth_date: birthDate === null || birthDate < '1900-01-02' ? null : birthDate,
      issued_at: need('issued_at', moment(cell('issued_at'))),
      product_code: need('product_code', cell('product_code')),
      quantity: need('quantity', decimal(cell('quantity'))),
      unit_price: need('unit_price', decimal(cell('unit_price'))),
      total: need('total', decimal(cell('total'))),
      note: need('note', cell('note')),
      due_date: need('due_date', day(cell('due_date'))),
    });
  }
  return rows;
}
