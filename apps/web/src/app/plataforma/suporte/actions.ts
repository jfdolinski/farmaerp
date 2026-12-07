"use server";

import { apiFetch, type ApiResult, catalogError } from "@/lib/api";
import type { Message } from "./support-logic";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const CHANGES = new Set(["take", "release", "close"]);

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
