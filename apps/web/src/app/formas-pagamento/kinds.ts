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
