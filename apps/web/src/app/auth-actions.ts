"use server";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { ENDING_DISCOUNTS_COOKIE, pdvAccessCode, ONBOARDING_COOKIE, safeNextPath, SESSION_COOKIE, sessionCookieOptions } from "@/lib/session-cookie";
import type { EndingDiscounts } from "./descontos/format";
import { type Onboarding, pendingBranches } from "./implantacao-de-filiais/logic";

/**
 * A cada entrada, confere as despesas obrigatórias das filiais de quem entrou e os descontos que terminam
 * em até dois dias e deixa marcado para os avisos abrirem na primeira tela. Quem não cuida disso não é
 * avisado. Se a conferência não responder (ou a senha precisar ser trocada antes), marca também: a tela
 * confere.
 */
async function markNotices(): Promise<void> {
  const store = await cookies();
  const mark = (name: string, show: boolean) => (show ? store.set(name, "1", sessionCookieOptions()) : store.delete(name));
  const [onboarding, ending] = await Promise.all([
    apiFetch<Onboarding>("/admin/branch-onboarding", { timeoutMs: 3_000 }),
    apiFetch<EndingDiscounts>("/admin/discount-rules/ending", { timeoutMs: 3_000 }),
  ]);
  mark(ONBOARDING_COOKIE, onboarding.ok ? pendingBranches(onboarding.data).length > 0 : onboarding.error.code !== "FA002");
  mark(ENDING_DISCOUNTS_COOKIE, ending.ok ? ending.data.total > 0 : ending.error.code !== "FA002");
}

export interface AuthFormState {
  error?: ApiError;
}

export async function login(
  _previous: AuthFormState,
  form: FormData,
): Promise<AuthFormState> {
  const result = await apiFetch<{ token: string; mustChangePassword: boolean }>(
    "/auth/login",
    {
      method: "POST",
      body: {
        email: String(form.get("email") ?? ""),
        password: String(form.get("password") ?? ""),
      },
    },
  );
  if (!result.ok) {
    return { error: result.error };
  }

  (await cookies()).set(SESSION_COOKIE, result.data.token, sessionCookieOptions());
  await markNotices();

  redirect(
    result.data.mustChangePassword
      ? "/trocar-senha"
      : safeNextPath(form.get("next")),
  );
}

/**
 * Entrada pelo atalho do PDV: troca o código de uso único pela sessão de quem está no caixa. Se o
 * navegador já tinha a sessão de outra pessoa, ela é encerrada. Código que não vale mais leva à
 * tela de entrada, com o aviso.
 */
export async function enterFromPdv(fragment: string): Promise<void> {
  const code = pdvAccessCode(fragment);
  const store = await cookies();
  if (!code) redirect(store.has(SESSION_COOKIE) ? "/" : "/login?pdv=1");
  const result = await apiFetch<{ token: string; mustChangePassword: boolean }>("/auth/web-access", {
    method: "POST",
    body: { code },
  });
  if (!result.ok) redirect("/login?pdv=1");
  if (store.has(SESSION_COOKIE)) await apiFetch("/auth/logout", { method: "POST" });
  store.set(SESSION_COOKIE, result.data.token, sessionCookieOptions());
  await markNotices();
  redirect(result.data.mustChangePassword ? "/trocar-senha" : "/");
}

export async function logout(): Promise<void> {
  await apiFetch("/auth/logout", { method: "POST" });
  const store = await cookies();
  store.delete(SESSION_COOKIE);
  store.delete(ONBOARDING_COOKIE);
  store.delete(ENDING_DISCOUNTS_COOKIE);
  redirect("/login");
}

/** Volta do cliente que o administrador da plataforma estava vendo. */
export async function leaveTenant(): Promise<void> {
  await apiFetch("/platform/access/leave", { method: "POST" });
  redirect("/plataforma");
}

export async function changePassword(
  _previous: AuthFormState,
  form: FormData,
): Promise<AuthFormState> {
  const result = await apiFetch("/auth/change-password", {
    method: "POST",
    body: {
      currentPassword: String(form.get("currentPassword") ?? ""),
      newPassword: String(form.get("newPassword") ?? ""),
    },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") {
      redirect("/login?expired=1");
    }
    return { error: result.error };
  }
  redirect("/terminais");
}
