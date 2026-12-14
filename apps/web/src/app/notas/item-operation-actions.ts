"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ItemOperationState {
  error?: ApiError;
  done?: boolean;
}

/** Escolhe a operação de um item da nota; vazio volta para a do cadastro pelo CFOP. */
export async function setItemOperation(_previous: ItemOperationState, form: FormData): Promise<ItemOperationState> {
  const invoiceId = String(form.get("invoiceId") ?? "");
  const itemId = String(form.get("itemId") ?? "");
  const result = await apiFetch(`/admin/purchase-invoice-items/${encodeURIComponent(itemId)}/operation`, {
    method: "PUT",
    body: { operationId: String(form.get("operationId") ?? "") || null },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/notas/${invoiceId}?aba=itens`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { done: true };
}
