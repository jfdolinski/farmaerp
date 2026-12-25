"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface CashActionState {
  error?: ApiError;
}

async function post(sessionId: string, path: string, body: unknown = {}): Promise<CashActionState> {
  const result = await apiFetch(`/admin/cash-sessions/${encodeURIComponent(sessionId)}/${path}`, { method: "POST", body });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/caixas")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return {};
}

/** Troca a forma de um pagamento: a cadastrada, na venda; o tipo, no crediário e na baixa da entrega. */
export async function changePayment(sessionId: string, source: string, paymentId: string, target: string): Promise<CashActionState> {
  return post(sessionId, "payment", { source, paymentId, ...(source === "sale" ? { formId: target } : { method: target }) });
}

/** Corrige o valor informado pelo operador no fechamento. */
export async function changeCounts(sessionId: string, counts: Record<string, number>, reason: string): Promise<CashActionState> {
  return post(sessionId, "counts", { counts, reason });
}

export async function finishReview(sessionId: string): Promise<CashActionState> {
  return post(sessionId, "finish");
}

export async function reopenReview(sessionId: string, reason: string): Promise<CashActionState> {
  return post(sessionId, "reopen", { reason });
}
