"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface WhatsappState {
  error?: ApiError;
  done?: boolean;
}

export interface ConnectState {
  error?: ApiError;
  status?: "connected" | "connecting";
  qrCode?: string | null;
  pairingCode?: string | null;
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();
const id = (form: FormData, field: string) => encodeURIComponent(text(form, field));

async function send<T>(path: string, method: "POST" | "PUT" | "DELETE", body?: unknown): Promise<{ ok: true; data: T } | { ok: false; error: ApiError }> {
  const result = await apiFetch<T>(path, { method, body, timeoutMs: 60_000 });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=/whatsapp&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { ok: false, error: result.error };
  }
  return { ok: true, data: result.data };
}

async function act(path: string, method: "POST" | "PUT" | "DELETE", body?: unknown): Promise<WhatsappState> {
  const result = await send(path, method, body);
  if (!result.ok) return { error: result.error };
  refresh();
  return { done: true };
}

/** Liga o número ou acompanha a leitura do QR Code (a tela chama de novo enquanto espera). */
export async function connectNumber(branchId: string): Promise<ConnectState> {
  const result = await send<ConnectState>(`/admin/whatsapp/${encodeURIComponent(branchId)}/connect`, "POST");
  if (!result.ok) return { error: result.error };
  if (result.data.status === "connected") refresh();
  return result.data;
}

export async function disconnectNumber(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act(`/admin/whatsapp/${id(form, "branchId")}/disconnect`, "POST");
}

export async function resumeNumber(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act(`/admin/whatsapp/${id(form, "branchId")}/resume`, "POST");
}

/** Limites de envio e de quem é o número. Número com letras vai como texto e a API recusa. */
export async function saveLimits(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  const number = (field: string) => {
    const raw = text(form, field);
    return /^\d{1,5}$/.test(raw) ? Number(raw) : raw;
  };
  return act(`/admin/whatsapp/${id(form, "branchId")}`, "PUT", {
    usesBranchId: text(form, "usesBranchId") || null,
    hourlyLimit: number("hourlyLimit"),
    dailyLimit: number("dailyLimit"),
    intervalSeconds: number("intervalSeconds"),
    windowStart: text(form, "windowStart"),
    windowEnd: text(form, "windowEnd"),
  });
}

export async function sendTest(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act(`/admin/whatsapp/${id(form, "branchId")}/messages`, "POST", {
    phone: text(form, "phone"),
    name: text(form, "name") || null,
    text: String(form.get("text") ?? ""),
  });
}

export async function cancelMessage(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act(`/admin/whatsapp/messages/${id(form, "id")}/cancel`, "POST");
}

export async function blockNumber(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act("/admin/whatsapp/blocked", "POST", { phone: text(form, "phone"), reason: text(form, "reason") || null });
}

export async function unblockNumber(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act(`/admin/whatsapp/blocked/${id(form, "id")}`, "DELETE");
}

/** Um tipo de mensagem automática: liga e desliga, texto e dias. Dias com letras vão como texto e a API recusa. */
export async function saveNotice(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  const days = text(form, "days")
    .split(/[\s,;]+/)
    .filter(Boolean)
    .map((value) => (/^\d{1,3}$/.test(value) ? Number(value) : value));
  return act(`/admin/whatsapp/${id(form, "branchId")}/notices/${id(form, "kind")}`, "PUT", {
    enabled: form.get("enabled") === "on",
    template: String(form.get("template") ?? ""),
    days,
  });
}

/** Mensagem avulsa pelo cadastro: uma mensagem para um cliente ou um fornecedor. */
export async function sendToRecipient(_previous: WhatsappState, form: FormData): Promise<WhatsappState> {
  return act(`/admin/whatsapp/recipients/${id(form, "target")}/${id(form, "recipientId")}/messages`, "POST", {
    branchId: text(form, "branchId"),
    text: String(form.get("text") ?? ""),
  });
}
