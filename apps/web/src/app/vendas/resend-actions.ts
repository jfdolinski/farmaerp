"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, catalogError, type ApiError } from "@/lib/api";
import type { SaleResendResult } from "./resend-logic";

/** Pede ao caixa de cada venda que reenvie (ou refaça) a nota; cada venda volta com o seu resultado. */
export async function requestResendMany(ids: string[]): Promise<{ results?: SaleResendResult[]; error?: ApiError }> {
  const answer = await apiFetch<{ results: { sale_id: string; sale_code: string | null; error_code: string | null }[] }>("/admin/sales/nfce-resend", {
    method: "POST",
    body: { saleIds: ids },
    timeoutMs: 60_000,
  });
  if (!answer.ok) {
    if (answer.error.code === "FA402") redirect("/login?next=%2Fvendas&expired=1");
    if (answer.error.code === "FA403") redirect("/trocar-senha");
    return { error: answer.error };
  }
  refresh();
  return {
    results: answer.data.results.map((row) => ({
      id: row.sale_id,
      code: row.sale_code,
      error: row.error_code ? { code: row.error_code, message: catalogError(row.error_code).message } : null,
    })),
  };
}
