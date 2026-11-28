"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface KeyRequestState {
  error?: ApiError;
  /** Hora do pedido aceito: limpa o campo da chave para a próxima. */
  doneAt?: number;
}

/** Pede a busca da nota pela chave de acesso: a ciência e o download saem pela rotina da Sefaz. */
export async function requestByKey(_previous: KeyRequestState, form: FormData): Promise<KeyRequestState> {
  const result = await apiFetch<{ id: string }>("/admin/purchase-key-requests", {
    method: "POST",
    body: { branchId: String(form.get("branchId") ?? ""), accessKey: String(form.get("accessKey") ?? "") },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/notas")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { doneAt: Date.now() };
}

export async function refreshKeyRequests(): Promise<void> {
  refresh();
}
