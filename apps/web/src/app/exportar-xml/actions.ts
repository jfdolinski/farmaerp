"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ExportFormState {
  error?: ApiError;
  /** A exportação entrou na fila. */
  queued?: boolean;
}

/** Pede a exportação: o arquivo é montado em segundo plano e aparece na lista. */
export async function requestExport(_previous: ExportFormState, form: FormData): Promise<ExportFormState> {
  const result = await apiFetch<{ id: string }>("/admin/fiscal/xml-exports", {
    method: "POST",
    body: {
      companyId: String(form.get("companyId") ?? ""),
      branchId: String(form.get("branchId") ?? "") || null,
      from: String(form.get("from") ?? ""),
      to: String(form.get("to") ?? ""),
      kinds: form.getAll("kinds").map(String),
    },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=%2Fexportar-xml&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  revalidatePath("/exportar-xml");
  return { queued: true };
}
