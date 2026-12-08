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
  /** Origem do título: a nota de compra ou a despesa (um dos dois vem preenchido). */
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
  due_date: string;
  amount: number;
  paid: number;
  balance: number;
  status: "open" | "partial" | "paid";
  paid_at: string | null;
  overdue: boolean;
  can_pay: boolean;
  payments: PayablePayment[];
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
