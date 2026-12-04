"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface PricesState {
  error?: ApiError;
  applied?: number;
}

/** Preço digitado (1.234,56 ou 1234.56). Inválido vai como texto e a API recusa. */
function priceOf(raw: string): number | string {
  const text = raw.trim();
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,7}(\.\d{1,2})?$/.test(normalized) ? Number(normalized) : text;
}

/** Aplica os produtos marcados (apply-<id>), com o preço (price-<id>), a família (family-<id>) e a decisão sobre os preços específicos de filial (exceptions-<id>). */
export async function applyPrices(_previous: PricesState, form: FormData): Promise<PricesState> {
  const id = String(form.get("id") ?? "");
  const items = [...form.keys()]
    .filter((key) => key.startsWith("apply-"))
    .map((key) => key.slice(6))
    .map((productId) => ({
      productId,
      price: priceOf(String(form.get(`price-${productId}`) ?? "")),
      family: form.get(`family-${productId}`) === "on",
      // Preço específico de filial: "close" encerra, o resto mantém.
      closeExceptions: form.get(`exceptions-${productId}`) === "close",
    }));
  const result = await apiFetch<{ applied: number }>(`/admin/purchase-invoices/${encodeURIComponent(id)}/prices`, {
    method: "POST",
    body: { items },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/notas/${id}?aba=precos`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { applied: result.data.applied };
}
