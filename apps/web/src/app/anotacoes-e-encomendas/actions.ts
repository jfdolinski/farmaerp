"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

const PATH = "/anotacoes-e-encomendas";
export type Done<T = object> = ({ ok: true } & T) | { ok: false; error: ApiError };
export interface Option {
  id: string;
  label: string;
}

function failure(error: ApiError): { ok: false; error: ApiError } {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(PATH)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { ok: false, error };
}
function changed() {
  revalidatePath(PATH);
  revalidatePath("/sugestao-de-compra");
}

/** Lança a anotação de compra ou a encomenda de cliente. */
export async function createPurchaseRequest(
  branchId: string, body: { kind: "note" | "customer_order"; productId: string; customerId?: string; quantity?: number; note?: string },
): Promise<Done> {
  const result = await apiFetch("/admin/purchase-requests", { method: "POST", body: { branchId, ...body } });
  if (!result.ok) return failure(result.error);
  changed();
  return { ok: true };
}

/** A encomenda foi entregue ao cliente. */
export async function deliverPurchaseRequest(id: string): Promise<Done> {
  const result = await apiFetch(`/admin/purchase-requests/${encodeURIComponent(id)}/deliver`, { method: "POST" });
  if (!result.ok) return failure(result.error);
  changed();
  return { ok: true };
}

/** Dispensa a anotação ou a encomenda, com motivo. */
export async function dismissPurchaseRequest(id: string, reason: string): Promise<Done> {
  const result = await apiFetch(`/admin/purchase-requests/${encodeURIComponent(id)}/dismiss`, { method: "POST", body: { reason: reason.trim().slice(0, 300) } });
  if (!result.ok) return failure(result.error);
  changed();
  return { ok: true };
}

/** Produtos pelo nome, código ou código de barras. */
export async function searchRequestProducts(query: string): Promise<Done<{ rows: Option[] }>> {
  const result = await apiFetch<{ id: string; code: string; display_name: string }[]>(`/admin/products?q=${encodeURIComponent(query.trim().slice(0, 100))}`);
  if (!result.ok) return failure(result.error);
  return { ok: true, rows: result.data.slice(0, 20).map((row) => ({ id: row.id, label: `${row.code} · ${row.display_name}` })) };
}

/** Clientes pelo nome, código ou documento, para a encomenda: quem lança encomenda busca mesmo sem ver o cadastro de clientes. */
export async function searchRequestCustomers(branchId: string, query: string): Promise<Done<{ rows: Option[] }>> {
  const result = await apiFetch<{ id: string; name: string; document_masked: string | null }[]>(
    `/admin/purchase-requests/customers?branch=${encodeURIComponent(branchId)}&q=${encodeURIComponent(query.trim().slice(0, 100))}`);
  if (!result.ok) return failure(result.error);
  return { ok: true, rows: result.data.map((row) => ({ id: row.id, label: row.document_masked ? `${row.name} · ${row.document_masked}` : row.name })) };
}
