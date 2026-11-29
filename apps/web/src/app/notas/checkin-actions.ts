"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface CheckinState {
  error?: ApiError;
  result?: { status: "done" | "divergent"; attempt: number; divergent: string[] };
  accepted?: boolean;
}

function failure(error: ApiError, path: string): CheckinState {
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
