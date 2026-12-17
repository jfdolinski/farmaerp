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
