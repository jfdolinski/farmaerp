"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface FractionSaveResult {
  error?: ApiError;
  done?: boolean;
  notice?: string;
}

/** Salva o novo fracionamento de todos os itens alterados de uma vez; o banco acerta estoque e custo. */
export async function saveFractions(
  invoiceId: string,
  items: { itemId: string; fraction: number }[],
  reason: string,
): Promise<FractionSaveResult> {
  const next = `/manutencao-notas/${invoiceId}?aba=itens`;
  const result = await apiFetch<{ changed: number }>(`/admin/purchase-invoices/${encodeURIComponent(invoiceId)}/fractions`, {
    method: "POST",
    body: { items, reason: reason.trim() },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(next)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  const changed = result.data.changed;
  return {
    done: true,
    notice: `Fracionamento alterado em ${changed} ${changed === 1 ? "item" : "itens"}. O estoque e o custo foram acertados.`,
  };
}

/** O que a exclusão da entrada desfaz e o que fica (prévia do banco). */
export interface DeletePreview {
  can_delete: boolean;
  has_return: boolean;
  items: number;
  open_titles: number;
  open_total: number;
  kept_titles: { line: number; number: string | null; due_date: string; amount: number; amount_due: number; paid: number; status: string }[];
  scheduled_prices: number;
  order_receipts: number;
}

export async function loadDeletePreview(invoiceId: string): Promise<{ error?: ApiError; preview?: DeletePreview }> {
  const result = await apiFetch<DeletePreview>(`/admin/purchase-invoices/${encodeURIComponent(invoiceId)}/delete-preview`);
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/manutencao-notas/${invoiceId}`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  return { preview: result.data };
}

/** Exclui a entrada da nota; deu certo, volta para a lista com o aviso. */
export async function deleteEntry(invoiceId: string, reason: string, label: string): Promise<{ error?: ApiError }> {
  const result = await apiFetch<{ removed_titles: number; kept_titles: number }>(
    `/admin/purchase-invoices/${encodeURIComponent(invoiceId)}/delete`,
    { method: "POST", body: { reason: reason.trim() }, timeoutMs: 60_000 },
  );
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent(`/manutencao-notas/${invoiceId}`)}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  const query = new URLSearchParams({ excluida: label, mantidos: String(result.data.kept_titles) });
  redirect(`/manutencao-notas?${query.toString()}`);
}
