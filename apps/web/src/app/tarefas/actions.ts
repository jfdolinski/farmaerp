"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface TaskState {
  error?: ApiError;
  done?: string;
}

function failure(error: ApiError, path: string): TaskState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(path)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Objeto que o formulário manda em um campo escondido; estragado vira vazio e a API recusa o que faltar. */
function objectOf(raw: FormDataEntryValue | null): Record<string, unknown> {
  try {
    const value: unknown = JSON.parse(String(raw ?? "{}"));
    return value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
  } catch {
    return {};
  }
}

/** Quem inicia fica responsável pela tarefa; o prazo para finalizar começa a contar. */
export async function startTask(_previous: TaskState, form: FormData): Promise<TaskState> {
  const result = await apiFetch(`/tasks/${encodeURIComponent(String(form.get("id") ?? ""))}/start`, { method: "POST" });
  if (!result.ok) return failure(result.error, "/tarefas");
  refresh();
  return {};
}

/** Guarda o preenchimento ou finaliza, conforme o botão usado. */
export async function saveTaskProgress(_previous: TaskState, form: FormData): Promise<TaskState> {
  const finish = form.get("intent") === "finish";
  const id = encodeURIComponent(String(form.get("id") ?? ""));
  const result = await apiFetch(`/tasks/${id}/${finish ? "finish" : "save"}`, {
    method: "POST",
    body: { answers: objectOf(form.get("answers")), note: String(form.get("note") ?? "").trim() || null },
  });
  if (!result.ok) return failure(result.error, "/tarefas");
  refresh();
  return { done: finish ? "Tarefa finalizada." : "Preenchimento guardado." };
}

export async function removeTaskFile(_previous: TaskState, form: FormData): Promise<TaskState> {
  const result = await apiFetch(`/tasks/files/${encodeURIComponent(String(form.get("id") ?? ""))}/remove`, { method: "POST" });
  if (!result.ok) return failure(result.error, "/tarefas");
  refresh();
  return {};
}

/** O gerente cancela, com motivo, a tarefa que ainda não foi finalizada. */
export async function cancelTask(_previous: TaskState, form: FormData): Promise<TaskState> {
  const result = await apiFetch(`/admin/tasks/${encodeURIComponent(String(form.get("id") ?? ""))}/cancel`, {
    method: "POST",
    body: { reason: String(form.get("reason") ?? "").trim() },
  });
  if (!result.ok) return failure(result.error, "/tarefas/acompanhamento");
  refresh();
  return { done: "Tarefa cancelada." };
}

/** O gerente avalia a tarefa finalizada: de 1 a 5 estrelas, com comentário opcional. */
export async function rateTask(_previous: TaskState, form: FormData): Promise<TaskState> {
  const result = await apiFetch(`/admin/tasks/${encodeURIComponent(String(form.get("id") ?? ""))}/rate`, {
    method: "POST",
    body: { rating: Number(form.get("rating")), comment: String(form.get("comment") ?? "").trim() || null },
  });
  if (!result.ok) return failure(result.error, "/tarefas/acompanhamento");
  refresh();
  return { done: "Avaliação gravada." };
}

/** Cria ou altera a rotina: o formulário monta os dados e o banco confere. */
export async function saveTaskRoutine(_previous: TaskState, form: FormData): Promise<TaskState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(id ? `/admin/task-routines/${encodeURIComponent(id)}` : "/admin/task-routines", {
    method: "POST",
    body: objectOf(form.get("data")),
  });
  if (!result.ok) return failure(result.error, "/tarefas/rotinas");
  refresh();
  return { done: id ? "Rotina alterada." : "Rotina criada: as tarefas chegam no horário marcado." };
}
