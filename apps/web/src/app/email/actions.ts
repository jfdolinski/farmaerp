"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface MailState {
  error?: ApiError;
  done?: boolean;
  test?: { ok: boolean; code: string | null; step: "smtp" | "imap" | null };
}

const text = (form: FormData, field: string) =>
  String(form.get(field) ?? "").trim();

async function send<T>(
  path: string,
  body: unknown,
): Promise<{ ok: true; data: T } | { ok: false; state: MailState }> {
  const result = await apiFetch<T>(path, {
    method: "POST",
    body,
    timeoutMs: 60_000,
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=/email&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { ok: false, state: { error: result.error } };
  }
  refresh();
  return { ok: true, data: result.data };
}

const branchPath = (form: FormData) =>
  `/admin/mail/accounts/${encodeURIComponent(text(form, "branchId"))}`;

/** Conta da filial: endereço, servidores e o que ela faz. Porta vazia ou com letras vai como texto e a API recusa. */
export async function saveAccount(
  _previous: MailState,
  form: FormData,
): Promise<MailState> {
  const port = (field: string) => {
    const raw = text(form, field);
    return /^\d{1,5}$/.test(raw) ? Number(raw) : raw;
  };
  const result = await send(branchPath(form), {
    address: text(form, "address"),
    smtpHost: text(form, "smtpHost"),
    smtpPort: port("smtpPort"),
    imapHost: text(form, "imapHost"),
    imapPort: port("imapPort"),
    sendCorrections: form.get("sendCorrections") === "on",
    fetchInvoices: form.get("fetchInvoices") === "on",
    sendPurchases: form.get("sendPurchases") === "on",
  });
  return result.ok ? { done: true } : result.state;
}

/** Senha de app: vai para a API, que cifra; nunca volta para a tela. */
export async function savePassword(
  _previous: MailState,
  form: FormData,
): Promise<MailState> {
  const result = await send(`${branchPath(form)}/password`, {
    password: String(form.get("password") ?? ""),
  });
  return result.ok ? { done: true } : result.state;
}

export async function testAccount(
  _previous: MailState,
  form: FormData,
): Promise<MailState> {
  const result = await send<NonNullable<MailState["test"]>>(
    `${branchPath(form)}/test`,
    {},
  );
  return result.ok ? { done: true, test: result.data } : result.state;
}
