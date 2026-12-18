/** Tipos base da forma de pagamento, com o código da NFC-e (tPag) que cada um usa. */
export const PAYMENT_KINDS = [
  { value: "cash", label: "Dinheiro", nfce: "01" },
  { value: "credit_card", label: "Cartão de crédito", nfce: "03" },
  { value: "debit_card", label: "Cartão de débito", nfce: "04" },
  { value: "pix", label: "PIX", nfce: "17" },
  { value: "agreement", label: "Convênio", nfce: "05" },
  { value: "return_credit", label: "Crédito de devolução", nfce: "05" },
  { value: "store_credit", label: "Crediário", nfce: "05" },
  { value: "cashback", label: "Cashback", nfce: "99" },
] as const;

export const kindLabel = (kind: string) => PAYMENT_KINDS.find((k) => k.value === kind)?.label ?? kind;
export const kindNfce = (kind: string) => PAYMENT_KINDS.find((k) => k.value === kind)?.nfce ?? "99";
export const isCard = (kind: string) => kind === "credit_card" || kind === "debit_card";

/**
 * Número do banco (2.50) no jeito brasileiro (2,5). Fica aqui, e não no arquivo dos formulários
 * ("use client"), porque a tela também o usa no servidor.
 */
export const percentText = (value: string | number) =>
  Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 2 });

/** Impressão do cupom ao finalizar a venda, pela forma de pagamento. */
export const RECEIPT_PRINT_OPTIONS: [string, string][] = [
  ["automatic", "Automática"],
  ["ask", "Perguntar"],
  ["none", "Não imprimir"],
];

export const receiptPrintLabel = (value: string | undefined) =>
  RECEIPT_PRINT_OPTIONS.find(([code]) => code === value)?.[1] ?? "Automática";
