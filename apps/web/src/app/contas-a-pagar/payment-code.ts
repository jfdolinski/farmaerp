// Código de barras de pagamento (boleto de banco, conta de consumo ou guia): o que a API devolve e os
// textos da tela. A conferência dos dígitos é do banco de dados.

export interface PaymentCode {
  /** Os 44 números, como ficam guardados. */
  barcode: string;
  /** Linha digitável, para mostrar e copiar. */
  line: string;
  /** Boleto de banco ou conta de consumo/guia. */
  kind: "boleto" | "utility";
  bank: string | null;
  /** Nulos quando não vêm no código. */
  amount: number | null;
  due_date: string | null;
  segment: string | null;
  company: string | null;
  /** Título ativo que já tem este código; vazio quando é de uma filial que a pessoa não vê. */
  used_by: {
    id?: string;
    branch_name?: string;
    number?: string | null;
    due_date?: string;
    amount?: number;
    status?: string;
    supplier_name?: string | null;
  } | null;
  /** Conta de consumo: fornecedor e tipo da última vez com a mesma empresa. */
  suggestion: { supplier_id: string; type_id: string } | null;
}

const BANKS: Record<string, string> = {
  "001": "Banco do Brasil", "033": "Santander", "041": "Banrisul", "077": "Inter", "084": "Uniprime", "085": "Ailos", "097": "Credisis",
  "104": "Caixa", "133": "Cresol", "136": "Unicred", "197": "Stone", "208": "BTG Pactual", "212": "Original", "237": "Bradesco",
  "260": "Nubank", "290": "PagBank", "323": "Mercado Pago", "336": "C6 Bank", "341": "Itaú", "380": "PicPay", "389": "Mercantil",
  "403": "Cora", "422": "Safra", "461": "Asaas", "633": "Rendimento", "655": "Votorantim", "707": "Daycoval", "748": "Sicredi", "756": "Sicoob",
};
const SEGMENTS: Record<string, string> = {
  "1": "Guia de prefeitura", "2": "Conta de água e esgoto", "3": "Conta de energia ou gás", "4": "Conta de telefone ou internet",
  "5": "Guia de órgão do governo", "6": "Carnê", "7": "Multa de trânsito",
};

const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const day = (iso: string) => iso.split("-").reverse().join("/");

/** O que foi lido, em uma frase; diz o que não veio no código e precisa ser digitado. */
export function codeText(code: PaymentCode): string {
  const origin =
    code.kind === "boleto"
      ? `Boleto do ${BANKS[code.bank ?? ""] ? `banco ${BANKS[code.bank ?? ""]}` : `banco ${code.bank}`}`
      : (SEGMENTS[code.segment ?? ""] ?? "Conta ou guia");
  const found = [code.amount !== null && `valor ${money(code.amount)}`, code.due_date !== null && `vencimento ${day(code.due_date)}`].filter(Boolean);
  const missing = [code.amount === null && "valor", code.due_date === null && "vencimento"].filter(Boolean);
  return `${origin}${found.length > 0 ? `: ${found.join(", ")}` : ""}.${missing.length > 0 ? ` O código não traz ${missing.join(" nem ")}: preencha à mão.` : ""}`;
}

/** Aviso do código que não bate com o título: o valor vale se for o do documento ou o valor a pagar. */
export function mismatchText(code: Pick<PaymentCode, "amount" | "due_date">, title: { amount: number | null; amountDue: number | null; dueDate: string }): string | null {
  const parts = [
    code.amount !== null && code.amount !== title.amount && code.amount !== title.amountDue && `de ${money(code.amount)}`,
    code.due_date !== null && title.dueDate !== "" && code.due_date !== title.dueDate && `para ${day(code.due_date)}`,
  ].filter(Boolean);
  return parts.length === 0 ? null : `O boleto é ${parts.join(" ")}.`;
}

/** Linha digitável encurtada para caber na tabela: o começo e o fim. */
export const shortLine = (line: string) => `${line.slice(0, 11)}…${line.slice(-6)}`;

/** Aviso do boleto que já está em outro título; null quando não está. */
export function usedText(code: PaymentCode): string | null {
  if (code.used_by === null) return null;
  const { supplier_name, due_date, amount, branch_name, status } = code.used_by;
  if (!due_date || amount === undefined) return "Este boleto já está no contas a pagar de outra filial.";
  return `Este boleto já está no contas a pagar: ${supplier_name ?? "sem fornecedor"}, ${money(amount)} para ${day(due_date)}, em ${branch_name}${status === "paid" ? " (já pago)" : ""}.`;
}
