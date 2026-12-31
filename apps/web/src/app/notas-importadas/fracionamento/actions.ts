"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface FractionTarget {
  linkId: string;
  branchId: string;
  fraction: number;
}

/** Refaz as notas importadas dos vínculos escolhidos; o banco acerta item, estoque e custo, tudo ou nada. */
export async function reprocessFractions(targets: FractionTarget[], reason: string): Promise<{ error?: ApiError; notice?: string }> {
  const result = await apiFetch<{ items: number; notes: number; stock_kept: number }>("/admin/imported-notes/fractions", {
    method: "POST",
    body: { targets, reason: reason.trim() },
    timeoutMs: 60_000,
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/notas-importadas/fracionamento")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  const { items, notes, stock_kept: kept } = result.data;
  const itemText = items === 1 ? "1 item corrigido" : `${items} itens corrigidos`;
  const noteText = notes === 1 ? "1 nota" : `${notes} notas`;
  const keptText =
    kept === 0
      ? ""
      : kept === items
        ? " O saldo não mudou: já tinha sido contado ou ajustado depois das notas."
        : ` Em ${kept} ${kept === 1 ? "item" : "itens"} só o custo mudou, porque o saldo já tinha sido contado ou ajustado.`;
  return { notice: `${itemText} em ${noteText}.${keptText} O Painel mostra a margem nova em até 15 minutos.` };
}
