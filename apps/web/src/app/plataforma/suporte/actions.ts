"use server";

import { apiFetch, type ApiResult, catalogError } from "@/lib/api";
import { type Call, type CallKind, type CallSetup, MAX_SIGNAL, type SignalKind } from "./call-logic";
import type { Message } from "./support-logic";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const CHANGES = new Set(["take", "release", "close"]);
const CALL_KINDS = new Set(["audio", "video"]);
const SIGNAL_KINDS = new Set(["offer", "answer", "candidate"]);

/** Identificador fora do formato: nem chega à API. */
const invalid = () => ({ ok: false as const, error: catalogError("FA005") });

/**
 * Pega a conversa da fila, devolve ou encerra. Quem pode e em que situação é regra do banco. A sessão
 * expirada volta como erro e a tela leva à entrada (a mesma tela trata as consultas periódicas).
 */
export async function changeConversation(id: string, change: "take" | "release" | "close"): Promise<ApiResult<{ status: string }>> {
  if (!UUID.test(id) || !CHANGES.has(change)) return invalid();
  return apiFetch<{ status: string }>(`/platform/support/conversations/${id}/${change}`, { method: "POST" });
}

/** Resposta em texto. O identificador nasce na tela: repetir o envio devolve a mesma mensagem. */
export async function sendText(conversationId: string, messageId: string, body: string): Promise<ApiResult<Message>> {
  if (!UUID.test(conversationId)) return invalid();
  return apiFetch<Message>(`/platform/support/conversations/${conversationId}/messages`, {
    method: "POST",
    body: { id: messageId, body },
  });
}

/**
 * Liga para a pessoa da conversa. O identificador nasce na tela; quem pode ligar e quando é regra do
 * banco. A resposta traz os servidores de apoio para abrir a conexão.
 */
export async function startCall(conversationId: string, id: string, kind: CallKind): Promise<ApiResult<CallSetup>> {
  if (!UUID.test(conversationId) || !UUID.test(id) || !CALL_KINDS.has(kind)) return invalid();
  return apiFetch<CallSetup>(`/platform/support/conversations/${conversationId}/calls`, { method: "POST", body: { id, kind } });
}

/** Atende ou recusa a chamada que a pessoa fez. */
export async function answerCall(id: string, accept: boolean): Promise<ApiResult<CallSetup>> {
  if (!UUID.test(id)) return invalid();
  return apiFetch<CallSetup>(`/platform/support/calls/${id}/answer`, { method: "POST", body: { accept: accept === true } });
}

/** Deixa um recado de conexão (oferta, resposta ou caminho de rede) para o outro lado da chamada. */
export async function sendCallSignal(id: string, kind: SignalKind, payload: string): Promise<ApiResult<{ seq: number }>> {
  if (!UUID.test(id) || !SIGNAL_KINDS.has(kind) || typeof payload !== "string" || payload === "" || payload.length > MAX_SIGNAL) {
    return invalid();
  }
  return apiFetch<{ seq: number }>(`/platform/support/calls/${id}/signals`, { method: "POST", body: { kind, payload } });
}

/** Encerra a chamada (repetir não muda nada). */
export async function endCall(id: string): Promise<ApiResult<{ call: Call }>> {
  if (!UUID.test(id)) return invalid();
  return apiFetch<{ call: Call }>(`/platform/support/calls/${id}/end`, { method: "POST" });
}
