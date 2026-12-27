// Textos e números das contas a pagar (usados na página e nos formulários).

export interface PayablePayment {
  id: string;
  paid_on: string;
  principal: number;
  interest: number;
  discount: number;
  paid_amount: number;
  method: string;
  note: string | null;
  paid_by_name: string;
  reversed_at: string | null;
  reversed_by_name: string | null;
  reversal_reason: string | null;
}

export interface PayableRow {
  id: string;
  branch_id: string;
  branch_name: string;
  /** Origem do título: a nota de compra ou a despesa (um dos dois vem preenchido); o boleto mesclado não tem nenhum. */
  invoice_id: string | null;
  invoice_number: number | null;
  invoice_series: number | null;
  expense_id: string | null;
  expense_type: string | null;
  expense_description: string | null;
  expense_competence: string | null;
  /** Despesa programada com valor ainda estimado. */
  expense_amount_pending: boolean;
  supplier_id: string | null;
  supplier_name: string;
  line: number;
  number: string | null;
  /** Linha digitável do boleto e o que o código traz (valor e vencimento). */
  barcode?: string | null;
  barcode_data?: { amount: number | null; due_date: string | null } | null;
  due_date: string;
  /** Valor do documento (a parcela da nota ou da despesa). */
  amount: number;
  /** Desconto, acréscimo e taxa de boleto do título: o valor a pagar é amount − discount + surcharge + bank_fee. */
  discount: number;
  surcharge: number;
  bank_fee: number;
  amount_due: number;
  paid: number;
  /** Saldo pelo valor a pagar. */
  balance: number;
  status: "open" | "partial" | "paid";
  paid_at: string | null;
  overdue: boolean;
  can_pay: boolean;
  /** Pode mudar desconto, acréscimo e taxa (título sem baixa). */
  can_adjust: boolean;
  /** Pode editar na linha (permissão "Alterar títulos a pagar"). */
  can_edit: boolean;
  /** Pode excluir (em aberto, sem baixa, de nota de compra, com a permissão "Excluir títulos a pagar"). */
  can_delete: boolean;
  /** Boleto que junta títulos de várias notas (merged_from traz os originais). */
  is_merge: boolean;
  /** Boleto importado de outro sistema: sem nota de entrada nem despesa. */
  is_import: boolean;
  /** Pode entrar numa mescla, ser dividido ou ter a mescla desfeita (em aberto, sem baixa, com "Alterar títulos a pagar"). */
  can_merge: boolean;
  can_split: boolean;
  can_unmerge: boolean;
  /** Título de onde esta parte saiu, quando veio de uma divisão. */
  split_from: { line: number; number: string | null; amount: number } | null;
  merged_from: MergedTitle[];
  expense_type_id: string | null;
  payments: PayablePayment[];
  adjustments: PayableAdjustment[];
  edits: PayableEdit[];
  /** Fora do combinado com o fornecedor: vence antes (due), taxa maior (fee), outro número de parcelas (count). */
  terms_issues?: ("due" | "fee" | "count")[];
  agreed_due_date: string | null;
  agreed_bank_fee: number | null;
  /** Parcelas combinadas e as que vieram na nota. */
  agreed_titles: number | null;
  confirmed_titles: number | null;
}

/** O que está fora do combinado, uma frase por motivo. O boleto mesclado não traz os valores: são dos títulos dele. */
export function termsText(row: PayableRow): string[] {
  const texts = {
    due: row.agreed_due_date ? `Vence antes: combinado ${dateText(row.agreed_due_date)}` : "Tem título que vence antes",
    fee: row.agreed_bank_fee !== null ? `Taxa maior: combinado ${brl(row.agreed_bank_fee)}` : "Tem título com taxa maior",
    count: row.agreed_titles !== null ? `Parcelas: ${row.confirmed_titles}, combinado ${row.agreed_titles}` : "Tem nota com outro número de parcelas",
  };
  return (row.terms_issues ?? []).map((issue) => texts[issue]);
}

/** Título original de um boleto mesclado, com a nota dele. */
export interface MergedTitle {
  id: string;
  line: number;
  number: string | null;
  due_date: string;
  amount: number;
  invoice_id: string | null;
  invoice_number: number | null;
  invoice_series: number | null;
}

/** Uma mudança de vencimento, número ou valor feita na linha. */
export interface PayableEdit {
  id: string;
  created_at: string;
  user_name: string;
  reason: string | null;
  previous_due_date: string;
  due_date: string;
  previous_number: string | null;
  number: string | null;
  previous_amount: number;
  amount: number;
  /** Linha digitável antes e depois. */
  previous_barcode?: string | null;
  barcode?: string | null;
}

/** Quantos títulos e quanto de saldo. */
export interface PayableSum {
  count: number;
  amount: number;
}

/** Somas dos cards: em aberto, vencido, vence hoje e vence nesta semana (segunda a domingo). */
export interface PayableTotals {
  open: PayableSum;
  overdue: PayableSum;
  today: PayableSum;
  week: PayableSum;
}

export interface PayableList {
  today: string;
  totals: PayableTotals;
  suppliers: { id: string; name: string }[];
  expense_types: { id: string; name: string }[];
  rows: PayableRow[];
}

/** Uma mudança de desconto, acréscimo e taxa depois do lançamento. */
export interface PayableAdjustment {
  id: string;
  created_at: string;
  user_name: string;
  reason: string | null;
  previous_discount: number;
  previous_surcharge: number;
  previous_bank_fee: number;
  discount: number;
  surcharge: number;
  bank_fee: number;
}

/** Os ajustes do título em texto curto ("desconto R$ 2,00 · taxa R$ 3,49"); vazio sem ajuste. */
export function adjustmentsText(values: { discount: number; surcharge: number; bank_fee: number }): string {
  return [
    values.discount > 0 && `desconto ${brl(values.discount)}`,
    values.surcharge > 0 && `acréscimo ${brl(values.surcharge)}`,
    values.bank_fee > 0 && `taxa ${brl(values.bank_fee)}`,
  ]
    .filter(Boolean)
    .join(" · ");
}

export const METHOD_LABELS: Record<string, string> = {
  boleto: "Boleto",
  pix: "PIX",
  transfer: "Transferência",
  cash: "Dinheiro",
  card: "Cartão",
  check: "Cheque",
  debit: "Débito em conta",
  other: "Outra",
};

export const STATUS_LABELS: Record<PayableRow["status"], string> = { open: "Em aberto", partial: "Parcial", paid: "Pago" };

const brlFormat = new Intl.NumberFormat("pt-BR", { style: "currency", currency: "BRL" });
export const brl = (value: number) => brlFormat.format(value);
export const dateText = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(0, 4)}`;
