"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface OperationConfirmationState {
  error?: ApiError;
  done?: boolean;
}

/** Envia à Sefaz a Confirmação da Operação da nota, em nome da empresa. */
export async function confirmOperation(_previous: OperationConfirmationState, form: FormData): Promise<OperationConfirmationState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/purchase-invoices/${encodeURIComponent(id)}/operation-confirmation`, {
    method: "POST",
    timeoutMs: 45_000,
  });
  // A recusa e a falta de resposta ficam registradas na nota: a tela mostra a situação nova junto com o erro.
  refresh();
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/notas/${id}?aba=confirmacao`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  return { done: true };
}
