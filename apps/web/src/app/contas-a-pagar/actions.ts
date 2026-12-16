"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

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

/** Desconto, acréscimo e taxa de boleto do título (só sem baixa), com o motivo opcional. */
export async function adjustTitle(_previous: PayableState, form: FormData): Promise<PayableState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/payables/${encodeURIComponent(id)}/adjustments`, {
    method: "POST",
    body: {
      discount: amountOf(form.get("discount")) ?? null,
      surcharge: amountOf(form.get("surcharge")) ?? null,
      bankFee: amountOf(form.get("bankFee")) ?? null,
      reason: String(form.get("reason") ?? "").trim() || null,
    },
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
