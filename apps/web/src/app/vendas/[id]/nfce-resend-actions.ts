"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface NfceResendState {
  error?: ApiError;
  done?: boolean;
}

/** Pede ao caixa da venda que reenvie (ou emita) a NFC-e; o pedido desce na próxima sincronização. */
export async function requestNfceResend(_previous: NfceResendState, form: FormData): Promise<NfceResendState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch<{ id: string }>(`/admin/sales/${encodeURIComponent(id)}/nfce-resend`, { method: "POST", body: {} });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/vendas/${id}`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { done: true };
}
