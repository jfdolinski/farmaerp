"use server";

import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ImportResult {
  applied: boolean;
  /** A primeira linha enviada era o cabeçalho. */
  header: boolean;
  total: number;
  created: number;
  updated: number;
  unchanged: number;
  failed: number;
  errors: { line: number; legacyCode: string | null; code: string; message: string; field: string | null }[];
}

export interface ImportState {
  error?: ApiError;
  result?: ImportResult;
}

/**
 * Conferir (não grava) ou importar uma parte da planilha de produtos. A tela lê o arquivo e envia
 * em partes, para mostrar o andamento e não depender de uma requisição longa.
 */
export async function importProducts(csv: string, mode: "preview" | "apply"): Promise<ImportState> {
  const result = await apiFetch<ImportResult>(mode === "apply" ? "/admin/products/import" : "/admin/products/import/preview", {
    method: "POST",
    csv,
    timeoutMs: 180_000,
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/produtos/importar")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  return { result: result.data };
}
