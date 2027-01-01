// Textos e conferências do desconto DVA (verba adicional), usados pela página do servidor e pelos formulários.

export interface DvaBranch {
  branch_id: string;
  branch_name: string;
  /** Vazio: a loja nunca teve verba. */
  amount: number | null;
  max_per_sale: number | null;
  used: number;
  reserved: number;
  remaining: number | null;
  can_manage: boolean;
}

export interface DvaCompetitor {
  id: string;
  name: string;
  branch_id: string;
  branch_name: string;
  can_manage: boolean;
}

export interface DvaUse {
  id: string;
  at: string;
  branch_name: string;
  status: "reserved" | "confirmed" | "released";
  sale_id: string | null;
  sale_code: string | null;
  user_name: string;
  scope: "item" | "sale";
  product_code: number | null;
  product_name: string | null;
  quantity: number | null;
  competitor_name: string;
  our_total: number;
  competitor_price: number;
  amount: number;
}

export interface DvaPanelData {
  branches: DvaBranch[];
  competitors: DvaCompetitor[];
  uses: DvaUse[];
}

/** Símbolo junto do texto: a situação não depende da cor. */
export const DVA_STATUS: Record<DvaUse["status"], string> = {
  reserved: "◷ Em andamento no caixa",
  confirmed: "✓ Vendido",
  released: "✕ Venda cancelada",
};

/** Mês do endereço (AAAA-MM) quando vale; senão, o de hoje. */
export const dvaMonth = (value: string, today: string) => (/^\d{4}-(0[1-9]|1[0-2])$/.test(value) ? value : today.slice(0, 7));

export const monthText = (month: string) => month.split("-").reverse().join("/");

/** Saldo da loja em palavras: sem verba, no limite ou além dela. */
export function remainingNote(row: DvaBranch): string | null {
  if (row.amount === null) return "Sem verba definida";
  if (row.amount === 0) return "DVA desligado";
  if ((row.remaining ?? 0) < 0) return "▼ Passou da verba";
  if (row.remaining === 0) return "■ Verba esgotada";
  return null;
}

/** O que falta na verba; vazio quando está pronta. O banco confere de novo. */
export function budgetProblem(branches: string[], amount: number | null, maxText: string, max: number | null): string | null {
  if (branches.length === 0) return "Escolha ao menos uma loja.";
  if (amount === null || amount < 0) return "Informe a verba do mês. Use zero para desligar o DVA na loja.";
  if (maxText.trim() === "") return null;
  if (max === null || max <= 0) return "O máximo por venda precisa ser maior que zero, ou fique em branco.";
  if (amount > 0 && max > amount) return "O máximo por venda não pode passar da verba do mês.";
  return null;
}

export function competitorProblem(branches: string[], name: string): string | null {
  if (branches.length === 0) return "Escolha ao menos uma loja.";
  const size = name.trim().length;
  return size < 2 || size > 60 ? "O nome do concorrente tem de 2 a 60 letras." : null;
}
