"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

const TYPE = "application/vnd.suri.payable-import+json";
const BACK = "/contas-a-pagar/importar";

/** Motivo da recusa de uma linha (o primeiro que o banco achou). */
export type RefusalReason = "cnpj" | "number" | "due_date" | "amount" | "adjustments" | "name" | "duplicate";

export interface ImportRow {
  line: number;
  status: "new" | "existing" | "refused";
  reason: RefusalReason | null;
  cnpj: string;
  supplier_name: string | null;
  supplier_new: boolean;
  number: string | null;
  due_date: string | null;
  amount: number | null;
  amount_due: number | null;
}

export interface PayableImportResult {
  applied: boolean;
  branch_id: string;
  branch_name: string;
  lines: number;
  new: number;
  existing: number;
  refused: number;
  amount_new: number;
  suppliers_new: number;
  rows: ImportRow[];
}

export interface PayableImportState {
  error?: ApiError;
  result?: PayableImportResult;
}

/** Prévia (não grava) ou importação do arquivo: entram as linhas novas; as já importadas e as recusadas ficam de fora. */
export async function runPayableImport(branch: string, csv: string, mode: "preview" | "apply"): Promise<PayableImportState> {
  const result = await apiFetch<PayableImportResult>(mode === "apply" ? "/admin/payable-import" : "/admin/payable-import/preview", {
    method: "POST",
    bulk: { type: TYPE, body: { branch, csv } },
    timeoutMs: 120_000,
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(BACK)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  if (mode === "apply") refresh();
  return { result: result.data };
}
