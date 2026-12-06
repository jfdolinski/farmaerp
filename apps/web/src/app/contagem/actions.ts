"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import { rulesFromForm } from "./labels";

export interface SampleFormState {
  error?: ApiError;
  done?: boolean;
  resolved?: number;
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();

function failure(error: ApiError, next: string): SampleFormState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(next)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Cria ou altera o agendamento (com `id`, altera). */
export async function saveSchedule(_previous: SampleFormState, form: FormData): Promise<SampleFormState> {
  const id = text(form, "id");
  const body = {
    branchId: text(form, "branchId"),
    name: text(form, "name"),
    assigneeId: text(form, "assigneeId"),
    frequency: text(form, "frequency"),
    startOn: text(form, "startOn"),
    rules: rulesFromForm((field) => text(form, field), form.getAll("categoryId").map(String)),
  };
  const result = id
    ? await apiFetch(`/admin/sample-counts/schedules/${encodeURIComponent(id)}`, { method: "PUT", body })
    : await apiFetch("/admin/sample-counts/schedules", { method: "POST", body });
  if (!result.ok) return failure(result.error, "/contagem");
  refresh();
  return { done: true };
}

export async function setScheduleActive(_previous: SampleFormState, form: FormData): Promise<SampleFormState> {
  const result = await apiFetch(`/admin/sample-counts/schedules/${encodeURIComponent(text(form, "id"))}/active`, {
    method: "POST",
    body: { active: text(form, "active") === "true" },
  });
  if (!result.ok) return failure(result.error, "/contagem");
  refresh();
  return { done: true };
}

/** Gera agora a contagem de hoje e abre. */
export async function generateCount(_previous: SampleFormState, form: FormData): Promise<SampleFormState> {
  const result = await apiFetch<{ id: string }>(`/admin/sample-counts/schedules/${encodeURIComponent(text(form, "id"))}/generate`, {
    method: "POST",
  });
  if (!result.ok) return failure(result.error, "/contagem");
  redirect(`/contagem/${result.data.id}`);
}

/** Ajusta o estoque ao contado (com a senha) ou mantém o saldo dos itens marcados. */
export async function resolveItems(_previous: SampleFormState, form: FormData): Promise<SampleFormState> {
  const id = text(form, "id");
  const action = text(form, "action");
  const itemIds = form.getAll("itemId").map(String);
  if (itemIds.length === 0) {
    return {
      error: { code: "FA005", message: "Marque pelo menos um produto.", action: "Marque na lista as diferenças que quer resolver.", retryable: false, traceId: null },
    };
  }
  const result = await apiFetch<{ resolved: number }>(`/admin/sample-counts/${encodeURIComponent(id)}/resolve`, {
    method: "POST",
    body: { action, itemIds, ...(action === "adjust" ? { password: String(form.get("password") ?? "") } : {}) },
  });
  if (!result.ok) return failure(result.error, `/contagem/${id}`);
  refresh();
  return { resolved: result.data.resolved };
}

export async function closeCount(_previous: SampleFormState, form: FormData): Promise<SampleFormState> {
  const id = text(form, "id");
  const result = await apiFetch(`/admin/sample-counts/${encodeURIComponent(id)}/close`, { method: "POST" });
  if (!result.ok) return failure(result.error, `/contagem/${id}`);
  refresh();
  return { done: true };
}
