"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface RunRoutineState {
  error?: ApiError;
  started?: boolean;
}

/** "Executar agora": a rotina começa em segundo plano; a tela acompanha pela lista. */
export async function runRoutine(_previous: RunRoutineState, form: FormData): Promise<RunRoutineState> {
  const code = String(form.get("code") ?? "");
  const result = await apiFetch<{ started: boolean }>(`/platform/routines/${encodeURIComponent(code)}/run`, { method: "POST" });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=/plataforma/rotinas&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { started: true };
}
