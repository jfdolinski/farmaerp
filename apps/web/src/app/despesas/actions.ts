"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ExpenseState {
  error?: ApiError;
  done?: string;
}

function failure(error: ApiError, path: string): ExpenseState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(path)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Lista que o formulário manda em um campo escondido; estragada vira lista vazia e a API recusa. */
function listOf(raw: FormDataEntryValue | null): unknown[] {
  try {
    const value: unknown = JSON.parse(String(raw ?? "[]"));
    return Array.isArray(value) ? value : [];
  } catch {
    return [];
  }
}

/** Lança a despesa com as parcelas, o rateio e, se marcada, já paga. */
export async function createExpense(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const text = (name: string) => String(form.get(name) ?? "").trim();
  const result = await apiFetch<{ id: string }>("/admin/expenses", {
    method: "POST",
    body: {
      branch: text("branch"),
      type: text("type"),
      supplier: text("supplier"),
      description: text("description") || null,
      document: text("document") || null,
      competence: text("competence"),
      amount: text("amount"),
      installments: listOf(form.get("installments")),
      allocations: form.get("shared") === "on" ? listOf(form.get("allocations")) : [],
      paid: form.get("paid") === "on" ? { paidOn: text("paidOn"), method: text("method") } : null,
    },
  });
  if (!result.ok) return failure(result.error, "/despesas");
  refresh();
  return { done: "Despesa lançada." };
}

export async function cancelExpense(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/expenses/${encodeURIComponent(id)}/cancel`, {
    method: "POST",
    body: { reason: String(form.get("reason") ?? "") },
  });
  if (!result.ok) return failure(result.error, "/despesas");
  refresh();
  return { done: "Despesa cancelada." };
}

/** Cria (sem id) ou altera um tipo de despesa. */
export async function saveExpenseType(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const id = String(form.get("id") ?? "");
  const body: { name: string; isActive?: boolean } = { name: String(form.get("name") ?? "") };
  if (form.has("isActive")) body.isActive = form.get("isActive") === "true";
  const result = await apiFetch<{ id: string }>(id ? `/admin/expense-types/${encodeURIComponent(id)}` : "/admin/expense-types", {
    method: "POST",
    body,
  });
  if (!result.ok) return failure(result.error, "/tipos-de-despesa");
  refresh();
  return { done: id ? "Tipo alterado." : "Tipo criado." };
}
