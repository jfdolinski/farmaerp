"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface TargetState {
  error?: ApiError;
  done?: boolean;
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();

function failure(error: ApiError): TargetState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/metas")}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** "1.234,5" → "1234.5". O que não for número segue como está para a API recusar. */
function amountValue(raw: string): string {
  const value = raw.replace(/R\$|\s/g, "");
  return value.includes(",") ? value.replaceAll(".", "").replace(",", ".") : value;
}

/** Lança a meta, ou muda o valor da que já existe com a mesma filial, mês, vendedor, tipo e alvo. */
export async function saveTarget(_previous: TargetState, form: FormData): Promise<TargetState> {
  // O tipo da tela junta tipo e medida: fabricante em unidades ou em faturamento.
  const [kind, measure] = text(form, "kind").split(":");
  const result = await apiFetch<{ id: string }>("/admin/sales-targets", {
    method: "POST",
    body: {
      branchId: text(form, "branchId"),
      month: text(form, "month"),
      sellerId: text(form, "sellerId") || null,
      kind,
      measure: measure ?? null,
      product: kind === "product" ? text(form, "product") : null,
      manufacturer: kind === "manufacturer" ? text(form, "manufacturer") : null,
      amount: amountValue(text(form, "amount")),
    },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: true };
}

export async function removeTarget(_previous: TargetState, form: FormData): Promise<TargetState> {
  const result = await apiFetch(`/admin/sales-targets/${encodeURIComponent(text(form, "id"))}`, { method: "DELETE" });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: true };
}
