"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import { parseEmails } from "./labels";

export interface AccountantFormState {
  error?: ApiError;
  saved?: boolean;
  /** O envio entrou na fila. */
  queued?: boolean;
}

function leave(error: ApiError): void {
  if (error.code === "FA402") redirect("/login?next=%2Fcontador&expired=1");
  if (error.code === "FA403") redirect("/trocar-senha");
}

/** Grava o contador da empresa. */
export async function saveAccountant(_previous: AccountantFormState, form: FormData): Promise<AccountantFormState> {
  const text = (name: string) => String(form.get(name) ?? "").trim();
  const result = await apiFetch(`/admin/fiscal/accountants/${encodeURIComponent(text("companyId"))}`, {
    method: "PUT",
    body: {
      name: text("name"),
      document: text("document"),
      crc: text("crc"),
      phone: text("phone"),
      emails: parseEmails(text("emails")),
      autoSend: form.get("autoSend") === "on",
      sendDay: Number(text("sendDay")),
      kinds: form.getAll("kinds").map(String),
      senderBranchId: text("senderBranchId") || null,
    },
  });
  if (!result.ok) {
    leave(result.error);
    return { error: result.error };
  }
  revalidatePath("/contador");
  return { saved: true };
}

/** "Enviar agora": manda (ou manda de novo) os XML de um mês ao contador. */
export async function sendNow(_previous: AccountantFormState, form: FormData): Promise<AccountantFormState> {
  const result = await apiFetch<{ id: string }>(`/admin/fiscal/accountants/${encodeURIComponent(String(form.get("companyId") ?? ""))}/dispatches`, {
    method: "POST",
    body: { month: String(form.get("month") ?? "") },
  });
  if (!result.ok) {
    leave(result.error);
    return { error: result.error };
  }
  revalidatePath("/contador");
  return { queued: true };
}
