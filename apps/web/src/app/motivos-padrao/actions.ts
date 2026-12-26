"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface ReasonState {
  error?: ApiError;
  done?: boolean;
}

/** Inclui (sem id) ou altera. As regras (texto repetido, um padrão por tela) ficam no banco. */
export async function saveReason(_previous: ReasonState, form: FormData): Promise<ReasonState> {
  const id = String(form.get("id") ?? "");
  const platform = form.get("platform") === "1";
  const area = platform ? "/platform/standard-reasons" : "/admin/standard-reasons";
  const list = (name: string) => form.getAll(name).map(String);
  const result = await apiFetch(id ? `${area}/${encodeURIComponent(id)}` : area, {
    method: id ? "PUT" : "POST",
    body: {
      reason: String(form.get("text") ?? "").trim(),
      places: list("places"),
      defaultPlaces: list("defaultPlaces"),
      active: form.get("active") !== "false",
    },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${platform ? "/plataforma" : "/motivos-padrao"}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { done: true };
}
