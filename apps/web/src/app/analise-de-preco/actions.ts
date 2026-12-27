"use server";

import { redirect } from "next/navigation";
import { apiFetch, type ApiError, type ApiResult } from "@/lib/api";
import type { CompetitorResult } from "../produtos/competitor-prices";
import type { Digest } from "./logic";

function checked<T>(result: ApiResult<T>): { ok: true; data: T } | { ok: false; error: ApiError } {
  if (result.ok) return { ok: true, data: result.data };
  if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/analise-de-preco")}&expired=1`);
  if (result.error.code === "FA403") redirect("/trocar-senha");
  return { ok: false, error: result.error };
}

/** Resumo da concorrência de até 200 produtos; só voltam os que têm preço no Catálogo. */
export async function loadSummaries(branchId: string, productIds: string[]) {
  return checked(
    await apiFetch<{ city: string | null; items: Digest[] }>("/catalog/competitor-prices/summary", {
      method: "POST", body: { productIds, branchId }, timeoutMs: 30_000,
    }),
  );
}

/** Todas as vendas da concorrência de um produto. */
export async function loadCompetitors(branchId: string, productId: string) {
  return checked(
    await apiFetch<CompetitorResult>("/catalog/competitor-prices", { method: "POST", body: { productIds: [productId], branchId }, timeoutMs: 30_000 }),
  );
}
