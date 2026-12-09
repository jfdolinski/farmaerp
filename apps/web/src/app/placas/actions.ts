"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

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

/** Muda o nome, liga ou desliga, ou exclui uma plaquinha. */
export async function updateCard(_previous: CardState, form: FormData): Promise<CardState> {
  const id = String(form.get("id") ?? "");
  const body: { label: string | null; active?: boolean; delete?: boolean } = { label: String(form.get("label") ?? "").trim() || null };
  if (form.has("active")) body.active = form.get("active") === "true";
  if (form.get("delete") === "true") body.delete = true;
  const result = await apiFetch(`/admin/quote-cards/${encodeURIComponent(id)}`, { method: "PUT", body });
  if (!result.ok) return failure(result.error);
  refresh();
  return { done: body.delete ? "Plaquinha excluída." : "Plaquinha alterada." };
}
