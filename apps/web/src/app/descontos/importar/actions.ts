"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface PromotionImportLine {
  line: number;
  barcode: string | null;
  name: string | null;
}

export interface PromotionImportResult {
  applied: boolean;
  /** A primeira linha enviada era o cabeçalho. */
  header: boolean;
  total: number;
  created: number;
  replaced: number;
  unchanged: number;
  failed: number;
  errors: (PromotionImportLine & { code: string; message: string; field: string | null })[];
  /** Linhas que entram, mas com o valor da promoção igual ou acima do preço atual. */
  warnings: PromotionImportLine[];
}

export interface PromotionImportState {
  error?: ApiError;
  result?: PromotionImportResult;
}

/** Conferir (não grava) ou importar a planilha de promoções. Filial vazia: rede inteira. */
export async function importPromotions(csv: string, mode: "preview" | "apply", branchId: string): Promise<PromotionImportState> {
  const query = branchId ? `?filial=${encodeURIComponent(branchId)}` : "";
  const path = mode === "apply" ? "/admin/discount-rules/import" : "/admin/discount-rules/import/preview";
  const result = await apiFetch<PromotionImportResult>(`${path}${query}`, { method: "POST", csv, timeoutMs: 120_000 });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/descontos?aba=importar")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  if (mode === "apply") refresh();
  return { result: result.data };
}
