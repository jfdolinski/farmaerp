"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { getError } from "@farmaerp/error-catalog";
import { apiFetch, type ApiError } from "@/lib/api";
import type { PaymentCode } from "./payment-code";

export interface PayableState {
  error?: ApiError;
  done?: string;
}

/** Valor digitado (1.234,56 ou 1234.56) para texto com ponto; inválido vai como está e a API recusa. */
function amountOf(raw: FormDataEntryValue | null): string | undefined {
  const text = String(raw ?? "").trim();
  if (text === "") return undefined;
  return text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
}

function failure(error: ApiError): PayableState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/contas-a-pagar")}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Confere o código de barras ou a linha digitável e traz o que há nele. */
export async function readPaymentCode(code: string): Promise<{ error?: ApiError; code?: PaymentCode }> {
  const result = await apiFetch<PaymentCode>("/admin/payables/code", { method: "POST", body: { code: String(code).slice(0, 200) } });
  if (!result.ok) return { error: failure(result.error).error };
  return { code: result.data };
}

/** Baixa de um título: data, valor do título pago, juros, desconto, forma e observação. */
export async function payTitle(_previous: PayableState, form: FormData): Promise<PayableState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch<{ id: string }>(`/admin/payables/${encodeURIComponent(id)}/payments`, {
    method: "POST",
    body: {
      paidOn: String(form.get("paidOn") ?? ""),
      principal: amountOf(form.get("principal")),
      interest: amountOf(form.get("interest")),
      discount: amountOf(form.get("discount")),
      method: String(form.get("method") ?? ""),
      note: String(form.get("note") ?? "").trim() || null,
    },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Baixa registrada." };
}

/** Desconto, acréscimo e taxa de boleto do título (só sem baixa), por quem dá baixa ou lança a origem: vão os três valores. */
export async function adjustFields(id: string, values: { discount: string; surcharge: string; bankFee: string }): Promise<PayableState> {
  const result = await apiFetch(`/admin/payables/${encodeURIComponent(id)}/adjustments`, {
    method: "POST",
    body: { discount: values.discount || null, surcharge: values.surcharge || null, bankFee: values.bankFee || null, reason: null },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Ajuste gravado." };
}

export async function reversePayment(_previous: PayableState, form: FormData): Promise<PayableState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/payables/payments/${encodeURIComponent(id)}/reverse`, {
    method: "POST",
    body: { reason: String(form.get("reason") ?? "") },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Baixa estornada." };
}

export interface TitlePatch {
  dueDate?: string;
  number?: string | null;
  barcode?: string | null;
  amount?: string;
  discount?: string;
  surcharge?: string;
  bankFee?: string;
  reason?: string;
}

/** Edição na linha: só o campo mudado vai (os valores já no formato da API). */
export async function editTitle(id: string, patch: TitlePatch): Promise<PayableState> {
  const result = await apiFetch(`/admin/payables/${encodeURIComponent(id)}`, { method: "PATCH", body: patch });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Título alterado." };
}

export interface BatchState extends PayableState {
  /** Títulos recusados (nenhum foi baixado): o id e o que a pessoa lê. */
  failed?: { id: string; code: string; message: string; action: string }[];
}

/** Baixa de vários títulos pelo saldo de cada um. Com algum recusado, nenhum é baixado. */
export async function payTitles(ids: string[], data: { paidOn: string; method: string; note: string }): Promise<BatchState> {
  const result = await apiFetch<{ paid: number; total: number; failed: { id: string; code: string }[] }>("/admin/payables/payments", {
    method: "POST",
    body: { ids, paidOn: data.paidOn, method: data.method, note: data.note.trim() || null },
  });
  if (!result.ok) return failure(result.error);
  if (result.data.failed.length > 0) {
    return {
      failed: result.data.failed.map(({ id, code }) => {
        const entry = getError(code);
        return { id, code, message: entry.message, action: entry.action };
      }),
    };
  }
  refresh();
  const total = result.data.total.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
  return { done: result.data.paid === 1 ? `1 título baixado: ${total}.` : `${result.data.paid} títulos baixados: ${total}.` };
}

/** Exclusão dos títulos marcados, com o motivo. Com algum recusado, nenhum é excluído. */
export async function deleteTitles(ids: string[], reason: string): Promise<BatchState> {
  const result = await apiFetch<{ deleted: number; total: number; failed: { id: string; code: string }[] }>("/admin/payables/delete", {
    method: "POST",
    body: { ids, reason: reason.trim() },
  });
  if (!result.ok) return failure(result.error);
  if (result.data.failed.length > 0) {
    return {
      failed: result.data.failed.map(({ id, code }) => {
        const entry = getError(code);
        return { id, code, message: entry.message, action: entry.action };
      }),
    };
  }
  refresh();
  const total = result.data.total.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
  return { done: result.data.deleted === 1 ? `1 título excluído: ${total}.` : `${result.data.deleted} títulos excluídos: ${total}.` };
}

/** Mescla os títulos marcados num boleto só (mesmo fornecedor e mesma filial). */
export async function mergeTitles(ids: string[], data: { dueDate: string; number: string }): Promise<PayableState> {
  const result = await apiFetch<{ id: string }>("/admin/payables/merge", {
    method: "POST",
    body: { ids, dueDate: data.dueDate || null, number: data.number.trim() || null },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: `${ids.length} títulos mesclados em um boleto.` };
}

/** Desfaz a mescla: os títulos originais voltam. */
export async function unmergeTitle(id: string): Promise<PayableState> {
  const result = await apiFetch<{ restored: number }>(`/admin/payables/${encodeURIComponent(id)}/unmerge`, { method: "POST", body: {} });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: `Mescla desfeita: ${result.data.restored} títulos voltaram.` };
}

/** Divide o título em partes que somam o valor dele (os valores já no formato da API). */
export async function splitTitle(id: string, parts: { amount: string; dueDate: string; number: string }[]): Promise<PayableState> {
  const result = await apiFetch<{ ids: string[] }>(`/admin/payables/${encodeURIComponent(id)}/split`, {
    method: "POST",
    body: { parts: parts.map((part) => ({ amount: part.amount, dueDate: part.dueDate, number: part.number.trim() || null })) },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: `Título dividido em ${result.data.ids.length} partes.` };
}
