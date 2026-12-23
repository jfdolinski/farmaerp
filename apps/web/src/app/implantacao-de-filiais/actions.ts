"use server";

import { refresh } from "next/cache";
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import { ONBOARDING_COOKIE } from "@/lib/session-cookie";

export interface ExemptionState {
  error?: ApiError;
}

/** Dispensa a despesa na filial, com o motivo, ou desfaz a dispensa (sem o campo do motivo). */
export async function setExemption(_previous: ExemptionState, form: FormData): Promise<ExemptionState> {
  const result = await apiFetch("/admin/branch-onboarding/expense-exemptions", {
    method: "PUT",
    body: {
      branch: String(form.get("branch") ?? ""),
      type: String(form.get("type") ?? ""),
      reason: form.has("reason") ? String(form.get("reason")).trim() : null,
    },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/implantacao-de-filiais")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return {};
}

/** Fecha o aviso da entrada: ele só volta no próximo login. */
export async function dismissOnboardingNotice(): Promise<void> {
  (await cookies()).delete(ONBOARDING_COOKIE);
}

/** "Cadastrar agora": fecha o aviso e abre a implantação (na filial, quando é uma só). */
export async function openOnboarding(form: FormData): Promise<void> {
  await dismissOnboardingNotice();
  const branch = String(form.get("branch") ?? "");
  redirect(branch ? `/implantacao-de-filiais?filial=${encodeURIComponent(branch)}` : "/implantacao-de-filiais");
}
