"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface AnswerState {
  error?: ApiError;
  done?: "approved" | "denied";
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();

/** Aprova ou recusa o pedido de liberação, confirmando a senha de quem responde. */
export async function answerRequest(_previous: AnswerState, form: FormData): Promise<AnswerState> {
  const approve = text(form, "decision") === "approve";
  const result = await apiFetch(`/admin/release-requests/${encodeURIComponent(text(form, "id"))}/answer`, {
    method: "POST",
    body: { approve, password: String(form.get("password") ?? ""), reason: text(form, "reason") || null },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/liberacoes/pedidos")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    // O pedido saiu da fila (respondido, cancelado ou vencido): a lista mostra a situação nova.
    if (result.error.code === "FA535" || result.error.code === "FA536") refresh();
    return { error: result.error };
  }
  refresh();
  return { done: approve ? "approved" : "denied" };
}
