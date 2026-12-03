"use server";

import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ImportResult {
  applied: boolean;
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

/** O Excel salva CSV em UTF-8 ou no padrão antigo do Windows: lê o primeiro que servir. */
function decode(bytes: ArrayBuffer): string {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1252").decode(bytes);
  }
}

/** Conferir (mode = preview, não grava) ou importar a planilha de produtos. */
export async function importProducts(form: FormData): Promise<ImportState> {
  const file = form.get("file");
  if (!(file instanceof File) || file.size === 0) {
    return { error: { code: "FA005", message: "Escolha a planilha (.csv).", action: "Salve a planilha como CSV e envie.", retryable: false, traceId: null } };
  }
  const preview = form.get("mode") !== "apply";
  const result = await apiFetch<ImportResult>(preview ? "/admin/products/import/preview" : "/admin/products/import", {
    method: "POST",
    csv: decode(await file.arrayBuffer()),
    timeoutMs: 300_000,
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/produtos/importar")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  return { result: result.data };
}
