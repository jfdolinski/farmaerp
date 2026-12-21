"use server";

import { apiFetch, type ApiResult } from "@/lib/api";
import type { SaveError, SaveItem, SheetRow } from "./sheet-logic";

export interface SaveResult {
  saved: number;
  errors: SaveError[];
  /** Os produtos salvos ou, com conflito, os dados de agora dos que outra pessoa mudou. */
  rows: SheetRow[];
}

/**
 * Grava a planilha: tudo ou nada. Sessão vencida volta como erro, sem mandar para a tela de entrada:
 * as mudanças ainda não salvas se perderiam.
 */
export async function saveSheet(items: SaveItem[], reason: string): Promise<ApiResult<SaveResult>> {
  return apiFetch<SaveResult>("/admin/product-sheet", {
    method: "POST",
    bulk: { type: "application/vnd.suri.product-sheet+json", body: { items, reason } },
    timeoutMs: 60_000,
  });
}
