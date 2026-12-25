"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface PaymentFormState {
  error?: ApiError;
  done?: boolean;
}

const text = (form: FormData, name: string) => {
  const value = form.get(name);
  return typeof value === "string" ? value.trim() : "";
};

/** Aceita 2,5 e 2.5. Vazio vira zero; o que não for número segue como texto para a API recusar. */
function numberValue(raw: string): number | string {
  if (raw === "") return 0;
  const parsed = Number(raw.replace(",", "."));
  return Number.isNaN(parsed) ? raw : parsed;
}

/** Contas do Pix por filial, montadas pela tela (JSON). Vazio: sem QR Code. Fora do formato vai como veio, para o banco recusar. */
function pixAccounts(raw: string): unknown {
  if (raw === "") return [];
  try {
    return JSON.parse(raw);
  } catch {
    return raw;
  }
}

/** Inclui (sem id) ou altera. As regras (nome repetido, bandeira só em cartão, tipo usado) ficam no banco. */
export async function savePaymentForm(_previous: PaymentFormState, form: FormData): Promise<PaymentFormState> {
  const id = text(form, "id");
  const body = {
    name: text(form, "name"),
    kind: text(form, "kind"),
    card_brand: text(form, "card_brand"),
    asks_authorization: form.get("asks_authorization") === "on",
    auto_print_check_coupon: form.get("auto_print_check_coupon") === "on",
    receipt_print: text(form, "receipt_print") || "automatic",
    // O dinheiro faz parte do fechamento sempre: a caixinha dele fica travada e não vem no formulário.
    in_cash_closing: text(form, "kind") === "cash" || form.get("in_cash_closing") === "on",
    fee_percent: numberValue(text(form, "fee_percent")),
    settlement_days: numberValue(text(form, "settlement_days")),
    position: numberValue(text(form, "position")),
    // Sem a chave (ou fora do PIX), o banco tira o QR Code: nome e cidade saem junto.
    pix: pixAccounts(text(form, "pix")),
    ...(id ? { active: text(form, "active") === "true" } : {}),
  };
  const result = id
    ? await apiFetch(`/admin/payment-forms/${encodeURIComponent(id)}`, { method: "PUT", body })
    : await apiFetch("/admin/payment-forms", { method: "POST", body });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=%2Fformas-pagamento&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { done: true };
}
