"use server";

import { apiFetch, type ApiError } from "@/lib/api";

export interface SignupState {
  error?: ApiError;
  done?: boolean;
}

/** Envia o cadastro. A API responde igual para qualquer CNPJ válido: a tela não revela quem é cliente. */
export async function requestSignup(_previous: SignupState, form: FormData): Promise<SignupState> {
  const text = (name: string) => String(form.get(name) ?? "");
  const result = await apiFetch("/public/signup", {
    method: "POST",
    body: { cnpj: text("cnpj"), email: text("email"), name: text("name"), whatsapp: text("whatsapp") },
  });
  return result.ok ? { done: true } : { error: result.error };
}

export interface ConfirmState {
  error?: ApiError;
  name?: string;
}

/** A pessoa abriu o link do e-mail e clicou em confirmar. */
export async function confirmSignup(_previous: ConfirmState, form: FormData): Promise<ConfirmState> {
  const result = await apiFetch<{ name: string }>("/public/signup/confirm", {
    method: "POST",
    body: { token: String(form.get("token") ?? "") },
  });
  return result.ok ? { name: result.data.name } : { error: result.error };
}
