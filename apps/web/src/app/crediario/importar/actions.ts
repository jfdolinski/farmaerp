"use server";

import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

const TYPE = "application/vnd.suri.credit-import+json";
const BACK = "/crediario/importar";

export type CustomerStatus =
  "linked" | "found" | "created" | "chosen" | "choose";

export interface ImportCustomer {
  customer_code: string;
  name: string;
  document: string | null;
  document_valid: boolean;
  notes: number;
  amount: number;
  status: CustomerStatus;
  customer_id: string | null;
  customer_name: string | null;
  customer_document: string | null;
}

export interface CreditImportResult {
  applied: boolean;
  branch_id: string;
  branch_name: string;
  lines: number;
  notes: number;
  notes_new: number;
  notes_existing: number;
  amount_new: number;
  amount_total: number;
  issued_from: string;
  issued_to: string;
  customers_created: number;
  accounts_opened: number;
  unresolved: number;
  unknown_products: number;
  unknown_product_codes: string[];
  customers: ImportCustomer[];
}

/** Escolha da prévia para um cliente do arquivo: um cliente daqui ou um CPF/CNPJ. */
export type Choice =
  { customerId: string; label: string } | { document: string };

export interface CreditImportState {
  error?: ApiError;
  result?: CreditImportResult;
}

function guard(error: ApiError) {
  if (error.code === "FA402")
    redirect(`/login?next=${encodeURIComponent(BACK)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
}

/** Prévia (não grava) ou importação do arquivo inteiro, com as escolhas dos clientes. */
export async function runCreditImport(
  csv: string,
  choices: Record<string, Choice>,
  mode: "preview" | "apply",
): Promise<CreditImportState> {
  const body = {
    csv,
    choices: Object.fromEntries(
      Object.entries(choices).map(([code, choice]) => [
        code,
        "customerId" in choice
          ? { customerId: choice.customerId }
          : { document: choice.document },
      ]),
    ),
  };
  const result = await apiFetch<CreditImportResult>(
    mode === "apply" ? "/admin/credit-import" : "/admin/credit-import/preview",
    {
      method: "POST",
      bulk: { type: TYPE, body },
      timeoutMs: 180_000,
    },
  );
  if (!result.ok) {
    guard(result.error);
    return { error: result.error };
  }
  return { result: result.data };
}

export interface CustomerOption {
  id: string;
  name: string;
  document_masked: string | null;
  city: string | null;
}

/** Busca de clientes já cadastrados para ligar ao cliente do arquivo. */
export async function searchCustomers(
  query: string,
): Promise<CustomerOption[]> {
  const text = query.trim().slice(0, 100);
  if (text.length < 2) return [];
  const result = await apiFetch<CustomerOption[]>(
    `/admin/customers?q=${encodeURIComponent(text)}`,
  );
  if (!result.ok) {
    guard(result.error);
    return [];
  }
  return result.data.slice(0, 10);
}
