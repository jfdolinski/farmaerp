"use server";

import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface PayableState {
  error?: ApiError;
  done?: { payable_total: number; difference: number };
}

/** Valor digitado no jeito brasileiro (1.234,56) ou com ponto. Inválido vai como texto e a API recusa. */
function amountOf(raw: string): number | string {
  const text = raw.trim();
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,13}(\.\d{1,2})?$/.test(normalized) ? Number(normalized) : text;
}

/** Desconto, acréscimo ou taxa: só vai quando digitado. */
function optionalAmountOf(raw: FormDataEntryValue | null): number | string | undefined {
  const text = String(raw ?? "").trim();
  return text === "" ? undefined : amountOf(text);
}

/** Confirma os títulos (campos number-N, due-N, amount-N, discount-N, surcharge-N, fee-N, code-N) e lança a nota. */
export async function confirmPayable(_previous: PayableState, form: FormData): Promise<PayableState> {
  const id = String(form.get("id") ?? "");
  const lines = [...new Set([...form.keys()].filter((key) => key.startsWith("amount-")).map((key) => key.slice(7)))];
  const titles = lines.map((line) => ({
    number: String(form.get(`number-${line}`) ?? "").trim() || null,
    dueDate: String(form.get(`due-${line}`) ?? "") || null,
    amount: amountOf(String(form.get(`amount-${line}`) ?? "")),
    discount: optionalAmountOf(form.get(`discount-${line}`)),
    surcharge: optionalAmountOf(form.get(`surcharge-${line}`)),
    bankFee: optionalAmountOf(form.get(`fee-${line}`)),
    barcode: String(form.get(`code-${line}`) ?? "").trim() || undefined,
  }));
  const result = await apiFetch<{ payable_total: number; difference: number }>(`/admin/purchase-invoices/${encodeURIComponent(id)}/payable`, {
    method: "POST",
    body: { titles },
    timeoutMs: 60_000,
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/notas/${id}?aba=pagar`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  // A nota foi lançada: segue para a atualização de preços.
  redirect(`/notas/${encodeURIComponent(id)}?aba=precos`);
}
