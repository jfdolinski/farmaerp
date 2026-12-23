"use server";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { pdvAccessCode, ONBOARDING_COOKIE, safeNextPath, SESSION_COOKIE, sessionCookieOptions } from "@/lib/session-cookie";
import { type Onboarding, pendingBranches } from "./implantacao-de-filiais/logic";

/**
 * A cada entrada, confere as despesas obrigatórias das filiais de quem entrou e, se faltar alguma,
 * deixa marcado para o aviso abrir na primeira tela. Quem não configura despesas não é avisado. Se a
 * conferência não responder (ou a senha precisar ser trocada antes), marca também: a tela confere.
 */
async function markOnboardingNotice(): Promise<void> {
  const store = await cookies();
  const result = await apiFetch<Onboarding>("/admin/branch-onboarding", { timeoutMs: 3_000 });
  const show = result.ok ? pendingBranches(result.data).length > 0 : result.error.code !== "FA002";
  if (show) store.set(ONBOARDING_COOKIE, "1", sessionCookieOptions());
  else store.delete(ONBOARDING_COOKIE);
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
  await markOnboardingNotice();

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
  await markOnboardingNotice();
  redirect(result.data.mustChangePassword ? "/trocar-senha" : "/");
}

export async function logout(): Promise<void> {
  await apiFetch("/auth/logout", { method: "POST" });
  const store = await cookies();
  store.delete(SESSION_COOKIE);
  store.delete(ONBOARDING_COOKIE);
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
