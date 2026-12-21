/**
 * Arquivo de contas a pagar em aberto de outro sistema: uma linha por boleto, separado por ";",
 * com a linha de títulos:
 *   cnpj_fornecedor;nome_fornecedor;numero_documento;vencimento;valor;desconto;acrescimo;taxa_boleto
 * As três últimas colunas são opcionais; colunas a mais são ignoradas. Números no formato
 * brasileiro (1.234,56) e datas dd/mm/aaaa ou aaaa-mm-dd.
 * Só a falta de uma coluna obrigatória recusa o arquivo (FA389). O que não dá para ler numa célula
 * segue nulo, e o banco recusa só aquela linha, com o motivo (app.import_payables).
 */
export interface PayableImportRow {
  line: number;
  cnpj: string;
  name: string;
  number: string;
  due_date: string | null;
  amount: string | null;
  discount: string | null;
  surcharge: string | null;
  bank_fee: string | null;
}

export const MAX_ROWS = 5_000;

const REQUIRED = {
  cnpj: 'cnpj_fornecedor',
  name: 'nome_fornecedor',
  number: 'numero_documento',
  due_date: 'vencimento',
  amount: 'valor',
} as const;
const OPTIONAL = { discount: 'desconto', surcharge: 'acrescimo', bank_fee: 'taxa_boleto' } as const;

type Column = keyof typeof REQUIRED | keyof typeof OPTIONAL;

/** Arquivo sem uma coluna obrigatória na linha de títulos. */
export class PayableImportFormatError extends Error {
  constructor(readonly column: string) {
    super(`Coluna ${column}.`);
  }
}

/** "13,5", "1.234,56" ou "R$ 10,00" → "1234.56"; vazio vale vazio; fora do formato, "?" (o banco recusa a linha). */
function decimal(value: string): string | null {
  const raw = value.trim().replace(/^R\$\s*/i, '');
  if (raw === '') return null;
  const text = raw.includes(',') ? raw.replace(/\./g, '').replace(',', '.') : raw;
  return /^\d{1,10}(\.\d{1,2})?$/.test(text) ? text : '?';
}

/** "25/01/2027" ou "2027-01-25" → "2027-01-25", conferindo o dia; o que não é data, nulo. */
function day(value: string): string | null {
  const text = value.trim().slice(0, 10);
  const br = /^(\d{2})\/(\d{2})\/(\d{4})$/.exec(text);
  const iso = br ? `${br[3]}-${br[2]}-${br[1]}` : text;
  if (!/^\d{4}-\d{2}-\d{2}$/.test(iso)) return null;
  const date = new Date(`${iso}T12:00:00Z`);
  return !Number.isNaN(date.getTime()) && date.toISOString().slice(0, 10) === iso ? iso : null;
}

export function readPayableImportCsv(text: string): PayableImportRow[] {
  const lines = text.replace(/^\uFEFF/, '').split(/\r?\n/);
  const titles = (lines[0] ?? '').split(';').map((cell) => cell.trim().toLowerCase());
  const index = {} as Record<Column, number>;
  for (const [field, title] of Object.entries(REQUIRED) as [Column, string][]) {
    const position = titles.indexOf(title);
    if (position < 0) throw new PayableImportFormatError(title);
    index[field] = position;
  }
  for (const [field, title] of Object.entries(OPTIONAL) as [Column, string][]) index[field] = titles.indexOf(title);

  const rows: PayableImportRow[] = [];
  for (let i = 1; i < lines.length; i += 1) {
    if (lines[i].replace(/;/g, '').trim() === '') continue;
    const cells = lines[i].split(';');
    const cell = (field: Column) => (index[field] < 0 ? '' : (cells[index[field]] ?? '').trim());
    rows.push({
      line: i + 1,
      cnpj: cell('cnpj').slice(0, 30),
      name: cell('name').slice(0, 200),
      number: cell('number').slice(0, 100),
      due_date: day(cell('due_date')),
      // Valor vazio também é linha recusada: segue nulo.
      amount: decimal(cell('amount')),
      discount: decimal(cell('discount')),
      surcharge: decimal(cell('surcharge')),
      bank_fee: decimal(cell('bank_fee')),
    });
  }
  return rows;
}
