"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import { parseNumbers } from "./logic";

export interface CardState {
  error?: ApiError;
  done?: string;
}

function failure(error: ApiError): CardState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/placas")}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Número digitado; vazio ou com letras vira NaN e a API recusa (FA298). */
const numberOf = (raw: FormDataEntryValue | null) => {
  const text = String(raw ?? "").trim();
  return /^\d+$/.test(text) ? Number(text) : Number.NaN;
};

/** Cadastra uma plaquinha ou uma faixa ("de 1 a 50"). As que já existem ficam como estão. */
export async function createCards(_previous: CardState, form: FormData): Promise<CardState> {
  // Número inválido vai como nulo e a API recusa com a mensagem da faixa (FA298).
  const valid = (n: number) => (Number.isNaN(n) ? null : n);
  const from = valid(numberOf(form.get("from")));
  const to = String(form.get("to") ?? "").trim() ? valid(numberOf(form.get("to"))) : from;
  const body = { branch_id: String(form.get("branchId") ?? ""), from, to, label: String(form.get("label") ?? "").trim() || null };
  const result = await apiFetch<{ created: number }>("/admin/quote-cards", { method: "POST", body });
  if (!result.ok) return failure(result.error);
  refresh();
  const created = result.data.created;
  return { done: created === 0 ? "Essas plaquinhas já estavam cadastradas." : created === 1 ? "1 plaquinha cadastrada." : `${created} plaquinhas cadastradas.` };
}

/** Está na loja (ok), perdida (lost) ou danificada (damaged), com observação. */
export async function setCondition(_previous: CardState, form: FormData): Promise<CardState> {
  const id = String(form.get("id") ?? "");
  const body = { condition: String(form.get("condition") ?? ""), note: String(form.get("note") ?? "").trim() || null };
  const result = await apiFetch(`/admin/quote-cards/${encodeURIComponent(id)}/condition`, { method: "PUT", body });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: "Situação alterada." };
}

export interface CheckPreview {
  present: number;
  in_use: number;
  missing: { id: string; number: number }[];
  found: number[];
  out_of_use: number[];
  unknown: number[];
}

/** Prévia da conferência. Texto que não dá para entender vai como lista vazia, e a API recusa (FA411). */
export async function previewCheck(branchId: string, text: string): Promise<{ error?: ApiError; preview?: CheckPreview }> {
  const body = { branch_id: branchId, numbers: parseNumbers(text) ?? [] };
  const result = await apiFetch<CheckPreview>("/admin/quote-cards/check/preview", { method: "POST", body });
  if (!result.ok) return failure(result.error);
  return { preview: result.data };
}

/** Grava a conferência; missing são as que a prévia mostrou e viram perdidas (vazio: só confere). */
export async function confirmCheck(branchId: string, text: string, missing: string[]): Promise<CardState> {
  const body = { branch_id: branchId, numbers: parseNumbers(text) ?? [], missing };
  const result = await apiFetch<{ checked: number; lost: number }>("/admin/quote-cards/check", { method: "POST", body });
  if (!result.ok) return failure(result.error);
  refresh();
  const { checked, lost } = result.data;
  const seen = checked === 1 ? "1 plaquinha conferida" : `${checked} plaquinhas conferidas`;
  return { done: `${seen}${lost === 0 ? "" : lost === 1 ? " e 1 marcada como perdida" : ` e ${lost} marcadas como perdidas`}.` };
}

export interface CardEvent {
  kind: string;
  at: string;
  note: string | null;
  user_name: string | null;
  quote_code: string | null;
}

export async function cardHistory(id: string): Promise<{ error?: ApiError; events?: CardEvent[] }> {
  const result = await apiFetch<CardEvent[]>(`/admin/quote-cards/${encodeURIComponent(id)}/history`);
  if (!result.ok) return failure(result.error);
  return { events: result.data };
}

/** Muda o nome ou exclui uma plaquinha. */
export async function updateCard(_previous: CardState, form: FormData): Promise<CardState> {
  const id = String(form.get("id") ?? "");
  const body: { label: string | null; delete?: boolean } = { label: String(form.get("label") ?? "").trim() || null };
  if (form.get("delete") === "true") body.delete = true;
  const result = await apiFetch(`/admin/quote-cards/${encodeURIComponent(id)}`, { method: "PUT", body });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: body.delete ? "Plaquinha excluída." : "Plaquinha alterada." };
}
