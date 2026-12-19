"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface CorrectionActionState {
  error?: ApiError;
  done?: boolean;
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();

function failure(error: ApiError, next: string): CorrectionActionState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(next)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Marca o pedido de carta de correção como feito (o comprador mandou ao fornecedor). */
export async function requestCorrection(_previous: CorrectionActionState, form: FormData): Promise<CorrectionActionState> {
  const id = text(form, "invoiceId");
  const result = await apiFetch(`/admin/purchase-invoices/${encodeURIComponent(id)}/correction/request`, { method: "POST" });
  if (!result.ok) return failure(result.error, `/notas/${id}?aba=correcao`);
  refresh();
  return { done: true };
}

/** Manda o pedido da carta ao fornecedor pelo WhatsApp, com o PDF. A pendência passa a pedida quando a mensagem sai. */
export async function sendCorrectionWhatsapp(_previous: CorrectionActionState, form: FormData): Promise<CorrectionActionState> {
  const id = text(form, "invoiceId");
  const result = await apiFetch(`/admin/purchase-invoices/${encodeURIComponent(id)}/correction/whatsapp`, { method: "POST" });
  if (!result.ok) return failure(result.error, `/notas/${id}?aba=correcao`);
  refresh();
  return { done: true };
}

/** Dispensa a pendência, com o motivo. */
export async function dismissCorrection(_previous: CorrectionActionState, form: FormData): Promise<CorrectionActionState> {
  const id = text(form, "invoiceId");
  const result = await apiFetch(`/admin/purchase-invoices/${encodeURIComponent(id)}/correction/dismiss`, {
    method: "POST",
    body: { reason: text(form, "reason") },
  });
  if (!result.ok) return failure(result.error, `/notas/${id}?aba=correcao`);
  refresh();
  return { done: true };
}

/** Prazo da rede para cobrar a carta do fornecedor. */
export async function setCorrectionDays(_previous: CorrectionActionState, form: FormData): Promise<CorrectionActionState> {
  const days = Number(text(form, "days"));
  const result = await apiFetch("/admin/purchase-correction-setting", {
    method: "POST",
    body: { reminderDays: Number.isInteger(days) ? days : text(form, "days") },
  });
  if (!result.ok) return failure(result.error, "/notas?aba=correcoes");
  refresh();
  return { done: true };
}
