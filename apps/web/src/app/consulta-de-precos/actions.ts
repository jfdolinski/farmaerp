"use server";

import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface PriceLookup {
  found: boolean;
  name?: string;
  manufacturer?: string | null;
  barcode?: string | null;
  /** Preço à vista, sem cliente; nulo quando o produto não tem preço na filial. */
  price?: number | null;
  /** Preço de tabela, antes dos descontos. */
  list_price?: number | null;
}

export type PriceLookupResult = { ok: true; data: PriceLookup } | { ok: false; error: ApiError };

/** Preço vigente do produto lido, para uma venda à vista e sem cliente na filial. */
export async function lookupPrice(branchId: string, code: string): Promise<PriceLookupResult> {
  const query = new URLSearchParams({ branch: branchId, code: code.trim().slice(0, 60) });
  const result = await apiFetch<PriceLookup>(`/admin/price-lookup?${query.toString()}`);
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/consulta-de-precos")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { ok: false, error: result.error };
  }
  return { ok: true, data: result.data };
}
