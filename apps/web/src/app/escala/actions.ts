"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ScheduleState {
  error?: ApiError;
  done?: string;
}

const PATH = "/escala/cadastros";

function failure(error: ApiError): ScheduleState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(PATH)}&expired=1`);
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

const branchOf = (form: FormData) => encodeURIComponent(String(form.get("branch") ?? ""));

export async function saveScheduleSetting(_previous: ScheduleState, form: FormData): Promise<ScheduleState> {
  const result = await apiFetch(`/admin/schedule/setting?branch=${branchOf(form)}`, { method: "PUT", body: objectOf(form.get("data")) });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Regras da escala gravadas." };
}

export async function saveScheduleShift(_previous: ScheduleState, form: FormData): Promise<ScheduleState> {
  const id = String(form.get("id") ?? "");
  const result = await apiFetch(`/admin/schedule/shifts${id ? `/${encodeURIComponent(id)}` : ""}?branch=${branchOf(form)}`, {
    method: "POST",
    body: objectOf(form.get("data")),
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: id ? "Turno alterado." : "Turno criado." };
}

/** Carga em horas (aceita vírgula) vira minutos; o que não for número segue para a API recusar. */
export async function setSchedulePerson(_previous: ScheduleState, form: FormData): Promise<ScheduleState> {
  const raw = String(form.get("weeklyHours") ?? "").trim().replace(",", ".");
  const hours = Number(raw);
  const weeklyMinutes = raw === "" ? null : Number.isFinite(hours) ? Math.round(hours * 60) : raw;
  const result = await apiFetch(`/admin/schedule/people/${encodeURIComponent(String(form.get("userId") ?? ""))}?branch=${branchOf(form)}`, {
    method: "PUT",
    body: { weeklyMinutes, preferredPeriod: String(form.get("preferredPeriod") ?? "") || null },
  });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Salvo." };
}

// ---- Grade: chamadas diretas da tela (um clique grava um lançamento) ----

export interface GridResult {
  error?: ApiError;
  copied?: number;
}

function gridFailure(error: ApiError): GridResult {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/escala")}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

const part = (value: string) => encodeURIComponent(value);

export async function setScheduleEntry(branch: string, userId: string, date: string, data: Record<string, unknown>): Promise<GridResult> {
  const result = await apiFetch(`/admin/schedule/entries/${part(userId)}/${part(date)}?branch=${part(branch)}`, { method: "PUT", body: data });
  if (!result.ok) return gridFailure(result.error);
  refresh();
  return {};
}

export async function setScheduleDay(branch: string, date: string, data: Record<string, unknown>): Promise<GridResult> {
  const result = await apiFetch(`/admin/schedule/days/${part(date)}?branch=${part(branch)}`, { method: "PUT", body: data });
  if (!result.ok) return gridFailure(result.error);
  refresh();
  return {};
}

export async function copyScheduleWeek(branch: string, source: string, target: string, weeks: number): Promise<GridResult> {
  const result = await apiFetch<{ copied: number }>(`/admin/schedule/copy-week?branch=${part(branch)}`, { method: "POST", body: { source, target, weeks } });
  if (!result.ok) return gridFailure(result.error);
  refresh();
  return { copied: result.data.copied };
}

export async function publishSchedule(branch: string, from: string, to: string): Promise<GridResult & { people?: number }> {
  const result = await apiFetch<{ people: number; days: number }>(`/admin/schedule/publish?branch=${part(branch)}`, { method: "POST", body: { from, to } });
  if (!result.ok) return gridFailure(result.error);
  refresh();
  return { people: result.data.people };
}
