"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";

export interface FlowFormState {
  error?: ApiError;
  done?: boolean;
}

const text = (form: FormData, name: string) => {
  const value = form.get(name);
  return typeof value === "string" ? value : "";
};

function finish(result: { ok: true } | { ok: false; error: ApiError }): FlowFormState {
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=%2Fflow&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { done: true };
}

/** Chave da filial no Flow: a API confere no Flow antes de guardar (cifrada). */
export async function setFlowKey(_previous: FlowFormState, form: FormData): Promise<FlowFormState> {
  const id = encodeURIComponent(text(form, "branchId"));
  return finish(await apiFetch(`/admin/flow-keys/${id}`, { method: "PUT", body: { key: text(form, "key") } }));
}

export async function clearFlowKey(_previous: FlowFormState, form: FormData): Promise<FlowFormState> {
  const id = encodeURIComponent(text(form, "branchId"));
  return finish(await apiFetch(`/admin/flow-keys/${id}`, { method: "DELETE" }));
}

/** Trava da separação na filial: com ela, só o pedido separado vai para o caixa. */
export async function setChannelSeparation(_previous: FlowFormState, form: FormData): Promise<FlowFormState> {
  const id = encodeURIComponent(text(form, "branchId"));
  return finish(await apiFetch(`/admin/flow-keys/${id}/separation`, { method: "PUT", body: { enabled: text(form, "enabled") === "true" } }));
}

/** Produto da taxa de entrega pelo código (vazio: sem produto). */
export async function setDeliveryFeeProduct(_previous: FlowFormState, form: FormData): Promise<FlowFormState> {
  const code = text(form, "productCode").trim();
  return finish(await apiFetch("/admin/delivery-settings", { method: "PUT", body: { productCode: code === "" ? null : code } }));
}
