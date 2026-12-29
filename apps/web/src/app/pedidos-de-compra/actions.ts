"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import type { OrderAction } from "./logic";

export type Done<T = object> = ({ ok: true } & T) | { ok: false; error: ApiError };
export interface SupplierOption {
  id: string;
  name: string;
  cnpj: string | null;
}
export interface ProductOption {
  id: string;
  code: string;
  name: string;
}

function failure(error: ApiError, next: string): { ok: false; error: ApiError } {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(next)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { ok: false, error };
}

/** Grava um pedido novo, em rascunho, e devolve o id. */
export async function createPurchaseOrder(
  branchId: string, supplierId: string, items: { productId: string; quantity: number }[], from = "/pedidos-de-compra",
): Promise<Done<{ id: string }>> {
  const result = await apiFetch<{ id: string }>("/admin/purchase-orders", { method: "POST", body: { branchId, supplierId, items } });
  if (!result.ok) return failure(result.error, from);
  revalidatePath("/pedidos-de-compra");
  return { ok: true, id: result.data.id };
}

/** Troca os produtos do rascunho. */
export async function savePurchaseOrderItems(orderId: string, items: { productId: string; quantity: number }[]): Promise<Done> {
  const path = `/pedidos-de-compra/${orderId}`;
  const result = await apiFetch(`/admin/purchase-orders/${encodeURIComponent(orderId)}`, { method: "PUT", body: { items } });
  if (!result.ok) return failure(result.error, path);
  revalidatePath(path);
  return { ok: true };
}

/** Enviar, voltar para rascunho, encerrar ou cancelar. */
export async function purchaseOrderAction(orderId: string, action: OrderAction): Promise<Done> {
  const path = `/pedidos-de-compra/${orderId}`;
  const result = await apiFetch(`/admin/purchase-orders/${encodeURIComponent(orderId)}/${action}`, { method: "POST" });
  if (!result.ok) return failure(result.error, path);
  revalidatePath(path);
  revalidatePath("/pedidos-de-compra");
  return { ok: true };
}

/** Manda o pedido ao fornecedor pelo WhatsApp (resumo e PDF); o rascunho passa a enviado. */
export async function sendPurchaseOrderWhatsapp(orderId: string): Promise<Done> {
  const path = `/pedidos-de-compra/${orderId}`;
  const result = await apiFetch(`/admin/purchase-orders/${encodeURIComponent(orderId)}/whatsapp`, { method: "POST" });
  if (!result.ok) return failure(result.error, path);
  revalidatePath(path);
  revalidatePath("/pedidos-de-compra");
  return { ok: true };
}

/** Fornecedores pelo nome, CPF ou CNPJ, para o pedido feito à mão. */
export async function searchOrderSuppliers(query: string): Promise<Done<{ rows: SupplierOption[] }>> {
  const result = await apiFetch<{ id: string; legal_name: string; trade_name: string | null; cnpj: string | null }[]>(
    `/admin/suppliers?limit=20&q=${encodeURIComponent(query.trim().slice(0, 100))}`);
  if (!result.ok) return failure(result.error, "/pedidos-de-compra");
  return { ok: true, rows: result.data.map((row) => ({ id: row.id, name: row.trade_name || row.legal_name, cnpj: row.cnpj })) };
}

/** Produtos pelo nome, código ou código de barras, para incluir no rascunho. */
export async function searchOrderProducts(query: string, orderId: string): Promise<Done<{ rows: ProductOption[] }>> {
  const result = await apiFetch<{ id: string; code: string; display_name: string }[]>(
    `/admin/products?q=${encodeURIComponent(query.trim().slice(0, 100))}`);
  if (!result.ok) return failure(result.error, `/pedidos-de-compra/${orderId}`);
  return { ok: true, rows: result.data.slice(0, 20).map((row) => ({ id: row.id, code: row.code, name: row.display_name })) };
}
