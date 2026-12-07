"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface CheckinState {
  error?: ApiError;
  result?: { status: "done" | "divergent"; attempt: number; divergent: string[] };
  accepted?: boolean;
}

function failure(error: ApiError, path: string): { error: ApiError } {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(path)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Quantidade digitada no jeito brasileiro (1.234,5) ou com ponto, até 3 casas. Vazio ou inválido vai como texto e a API recusa. */
function quantityOf(raw: string): number | string {
  const text = raw.trim();
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,8}(\.\d{1,3})?$/.test(normalized) ? Number(normalized) : text;
}

/** A contagem de todos os itens em unidades de estoque (campos q-<id do item>). */
export async function submitCheckin(_previous: CheckinState, form: FormData): Promise<CheckinState> {
  const id = String(form.get("id") ?? "");
  const counts = [...form.entries()]
    .filter(([key]) => key.startsWith("q-"))
    .map(([key, value]) => ({ itemId: key.slice(2), stockQuantity: quantityOf(String(value)) }));
  const result = await apiFetch<NonNullable<CheckinState["result"]>>(`/admin/purchase-invoices/${encodeURIComponent(id)}/checkin`, {
    method: "POST",
    body: { counts },
  });
  if (!result.ok) return failure(result.error, `/notas/${id}?aba=conferencia`);
  refresh();
  return { result: result.data };
}

/** Fracionamento do item na conferência: grava no vínculo do código do fornecedor. */
export async function setCheckinFraction(invoiceId: string, itemId: string, raw: string): Promise<{ error?: ApiError }> {
  const result = await apiFetch(`/admin/purchase-invoice-items/${encodeURIComponent(itemId)}/checkin-fraction`, {
    method: "POST",
    body: { fraction: quantityOf(raw) },
  });
  if (!result.ok) return failure(result.error, `/notas/${invoiceId}?aba=conferencia`);
  refresh();
  return {};
}

export interface CheckinBatch {
  number: string;
  quantity: number;
  expires_on: string;
  manufactured_on: string | null;
}

export interface CheckinComparison {
  status?: "under" | "match" | "over";
  /** Os lotes do item, com as quantidades: só quando confere. */
  batches?: CheckinBatch[];
  error?: ApiError;
}

/** Compara o contado (unidades de estoque) com a nota sem revelar a quantidade: abaixo, confere ou passou. */
export async function compareCheckin(invoiceId: string, itemId: string, raw: string): Promise<CheckinComparison> {
  const result = await apiFetch<CheckinComparison>(`/admin/purchase-invoice-items/${encodeURIComponent(itemId)}/checkin-compare`, {
    method: "POST",
    body: { stockQuantity: quantityOf(raw) },
  });
  if (!result.ok) return failure(result.error, `/notas/${invoiceId}?aba=conferencia`);
  return { status: result.data.status, batches: result.data.batches };
}

export async function acceptCheckin(_previous: CheckinState, form: FormData): Promise<CheckinState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/purchase-invoices/${encodeURIComponent(id)}/checkin/accept`, {
    method: "POST",
    body: { reason: String(form.get("reason") ?? "").trim() },
  });
  if (!result.ok) return failure(result.error, `/notas/${id}?aba=conferencia`);
  refresh();
  return { accepted: true };
}

export interface GroupResult {
  group: string | null;
  invoices: { id: string; number: number; series: number; status: "done" | "divergent" | "accepted"; divergent: number }[];
}

/** Conferência pela quantidade da nota, sem contagem (uma nota). */
export async function fillCheckin(invoiceId: string): Promise<{ error?: ApiError }> {
  const result = await apiFetch(`/admin/purchase-invoices/${encodeURIComponent(invoiceId)}/checkin/by-invoice`, { method: "POST" });
  if (!result.ok) return failure(result.error, `/notas/${invoiceId}?aba=conferencia`);
  refresh();
  return {};
}

const groupPath = (invoiceIds: string[]) => `/notas/conferencia?notas=${invoiceIds.join(",")}`;

/** Fracionamento de um produto do grupo: grava no vínculo do fornecedor, pelo item que tem o vínculo. */
export async function setGroupFraction(invoiceIds: string[], itemId: string, raw: string): Promise<{ error?: ApiError }> {
  const result = await apiFetch(`/admin/purchase-invoice-items/${encodeURIComponent(itemId)}/checkin-fraction`, {
    method: "POST",
    body: { fraction: quantityOf(raw) },
  });
  if (!result.ok) return failure(result.error, groupPath(invoiceIds));
  refresh();
  return {};
}

/** Compara o contado do produto com a soma das notas do grupo, sem revelar a quantidade. */
export async function compareGroup(invoiceIds: string[], productId: string, raw: string): Promise<CheckinComparison> {
  const result = await apiFetch<CheckinComparison>("/admin/purchase-checkin-groups/compare", {
    method: "POST",
    body: { invoiceIds, productId, stockQuantity: quantityOf(raw) },
  });
  if (!result.ok) return failure(result.error, groupPath(invoiceIds));
  return { status: result.data.status };
}

/** A contagem do grupo, por produto, em unidades de estoque. */
export async function submitGroup(
  invoiceIds: string[],
  counts: { productId: string; value: string }[],
): Promise<{ error?: ApiError; result?: GroupResult }> {
  const result = await apiFetch<GroupResult>("/admin/purchase-checkin-groups/submit", {
    method: "POST",
    body: { invoiceIds, counts: counts.map((count) => ({ productId: count.productId, stockQuantity: quantityOf(count.value) })) },
  });
  if (!result.ok) return failure(result.error, groupPath(invoiceIds));
  return { result: result.data };
}

/** O grupo conferido pela quantidade das notas, sem contagem. */
export async function fillGroup(invoiceIds: string[]): Promise<{ error?: ApiError; result?: GroupResult }> {
  const result = await apiFetch<GroupResult>("/admin/purchase-checkin-groups/by-invoice", { method: "POST", body: { invoiceIds } });
  if (!result.ok) return failure(result.error, groupPath(invoiceIds));
  return { result: result.data };
}
