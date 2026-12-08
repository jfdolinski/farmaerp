"use server";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { pdvAccessCode, safeNextPath, SESSION_COOKIE, sessionCookieOptions } from "@/lib/session-cookie";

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
  redirect(result.data.mustChangePassword ? "/trocar-senha" : "/");
}

export async function logout(): Promise<void> {
  await apiFetch("/auth/logout", { method: "POST" });
  (await cookies()).delete(SESSION_COOKIE);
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
