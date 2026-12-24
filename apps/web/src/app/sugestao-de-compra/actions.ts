"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import type { RequestFilters, Suggestion } from "./logic";

const PATH = "/sugestao-de-compra";
/** Tipo próprio da API: "Selecionar todos" numa caixa grande passa do limite comum do corpo. */
const CONTENT_TYPE = "application/vnd.suri.purchase-suggestion+json";
type Result<T> = { ok: true; data: T } | { ok: false; error: ApiError };

function failure(error: ApiError): { ok: false; error: ApiError } {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(PATH)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { ok: false, error };
}

/** Os produtos a comprar pela base e pelos filtros marcados. */
export async function loadSuggestion(filters: RequestFilters): Promise<Result<Suggestion>> {
  const result = await apiFetch<Suggestion>("/admin/purchase-suggestion/list", { method: "POST", bulk: { type: CONTENT_TYPE, body: filters }, timeoutMs: 60_000 });
  return result.ok ? { ok: true, data: result.data } : failure(result.error);
}

/** Grava os pedidos do fornecedor em rascunho, um por filial: ou todos ou nenhum. */
export async function saveSupplierOrders(
  supplierId: string, orders: { branchId: string; items: { productId: string; quantity: number }[] }[],
): Promise<Result<{ branchId: string; id: string }[]>> {
  const result = await apiFetch<{ orders: { branchId: string; id: string }[] }>("/admin/purchase-orders/batch", {
    method: "POST", bulk: { type: CONTENT_TYPE, body: { supplierId, orders } }, timeoutMs: 60_000,
  });
  if (!result.ok) return failure(result.error);
  revalidatePath("/pedidos-de-compra");
  return { ok: true, data: result.data.orders };
}
