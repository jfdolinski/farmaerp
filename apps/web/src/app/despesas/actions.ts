"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import { launchedText } from "./format";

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
  const installments = listOf(form.get("installments"));
  const payable = form.get("payable") === "true";
  const result = await apiFetch<{ id: string }>("/admin/expenses", {
    method: "POST",
    body: {
      branch: text("branch"),
      type: text("type"),
      supplier: text("supplier"),
      description: text("description") || null,
      document: text("document") || null,
      competence: text("competence") || null,
      amount: text("amount"),
      installments,
      allocations: form.get("shared") === "on" ? listOf(form.get("allocations")) : [],
      paid: form.get("paid") === "on" ? { paidOn: text("paidOn"), method: text("method") } : null,
      taxes: listOf(form.get("taxes")),
    },
  });
  if (!result.ok) return failure(result.error, payable ? "/contas-a-pagar/novo" : "/despesas");
  refresh();
  if (!payable) return { done: "Despesa lançada." };
  return { done: installments.length === 1 ? "Título lançado no contas a pagar." : `${installments.length} títulos lançados no contas a pagar.` };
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
  const body: { name: string; isActive?: boolean; isRequired?: boolean } = { name: String(form.get("name") ?? "") };
  if (form.has("isActive")) body.isActive = form.get("isActive") === "true";
  // Sem o campo, a API deixa a marca como está.
  if (form.has("isRequired")) body.isRequired = form.get("isRequired") === "true";
  const result = await apiFetch<{ id: string }>(id ? `/admin/expense-types/${encodeURIComponent(id)}` : "/admin/expense-types", {
    method: "POST",
    body,
  });
  if (!result.ok) return failure(result.error, "/tipos-de-despesa");
  refresh();
  return { done: id ? "Tipo alterado." : "Tipo criado." };
}

/** Confirma ou ajusta o valor e o vencimento da despesa programada. */
export async function confirmExpenseAmount(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const id = String(form.get("id") ?? "");
  const raw = String(form.get("amount") ?? "").trim();
  const result = await apiFetch(`/admin/expenses/${encodeURIComponent(id)}/amount`, {
    method: "POST",
    body: { amount: raw.includes(",") ? raw.replace(/\./g, "").replace(",", ".") : raw, dueDate: String(form.get("dueDate") ?? "") || null },
  });
  if (!result.ok) return failure(result.error, "/despesas");
  refresh();
  return { done: "Valor confirmado." };
}

/** Cria (sem id) ou altera uma programação de despesa. */
export async function saveExpenseSchedule(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const text = (name: string) => String(form.get(name) ?? "").trim();
  const id = text("id");
  const amount = text("amount");
  const result = await apiFetch<{ id: string; dueDates: string[] }>(id ? `/admin/expense-schedules/${encodeURIComponent(id)}` : "/admin/expense-schedules", {
    method: "POST",
    body: {
      type: text("type"),
      branch: text("branch"),
      supplier: text("supplier"),
      description: text("description") || null,
      dueDay: Number.parseInt(text("dueDay"), 10),
      amount: amount.includes(",") ? amount.replace(/\./g, "").replace(",", ".") : amount,
      amountKind: text("amountKind"),
      allocations: form.get("shared") === "on" ? listOf(form.get("allocations")) : [],
      startsOn: text("startsOn"),
      endsOn: text("endsOn") || null,
      isActive: form.get("isActive") !== "false",
      senderEmail: text("senderEmail") || null,
    },
  });
  if (!result.ok) return failure(result.error, "/despesas-programadas");
  refresh();
  return { done: `${id ? "Programação alterada." : "Programação criada."}${launchedText(result.data.dueDates)}` };
}

/** Informa ou corrige os impostos da despesa. */
export async function saveExpenseTaxes(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/expenses/${encodeURIComponent(id)}/taxes`, { method: "POST", body: { taxes: listOf(form.get("taxes")) } });
  if (!result.ok) return failure(result.error, "/despesas");
  refresh();
  return { done: "Impostos gravados." };
}

/** Vincula a fatura que chegou por e-mail a uma despesa. */
export async function linkExpenseMail(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch<{ outcome: string }>(`/admin/expenses/mails/${encodeURIComponent(id)}/link`, {
    method: "POST",
    body: { expense: String(form.get("expense") ?? "") },
  });
  if (!result.ok) return failure(result.error, "/faturas-por-email");
  refresh();
  return {
    done: result.data.outcome === "updated" ? "Fatura vinculada: a despesa foi atualizada."
      : result.data.outcome === "unchanged" ? "Fatura vinculada: confere com a despesa."
        : "Fatura vinculada. A despesa não foi alterada: confira o aviso.",
  };
}

/** Marca o aviso da fatura como conferido. */
export async function resolveExpenseMail(_previous: ExpenseState, form: FormData): Promise<ExpenseState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/expenses/mails/${encodeURIComponent(id)}/resolve`, { method: "POST" });
  if (!result.ok) return failure(result.error, "/faturas-por-email");
  refresh();
  return { done: "Fatura conferida." };
}
