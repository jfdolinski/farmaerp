import { setTimeout as sleep } from 'node:timers/promises';

// Falhas em que nada chegou ao servidor: repetir é seguro.
const NOT_SENT = new Set(['UND_ERR_CONNECT_TIMEOUT', 'ECONNREFUSED', 'ENOTFOUND', 'EAI_AGAIN', 'EHOSTUNREACH', 'ENETUNREACH']);

/** A conexão nem abriu (o pedido não chegou ao servidor). */
export function notSent(error) {
  const cause = error?.cause;
  return [cause, ...(cause?.errors ?? [])].some((e) => NOT_SENT.has(e?.code));
}

/** Motivo curto para o log, sem endereço (o de publicação é segredo). */
export const reasonOf = (error) => error?.cause?.code ?? error?.name ?? 'falha';

/** Repete [attempt] até devolver algo diferente de undefined ou passar o prazo (devolve undefined). */
export async function until(attempt, { timeoutMs, everyMs, wait = sleep, now = Date.now }) {
  const deadline = now() + timeoutMs;
  for (;;) {
    const result = await attempt();
    if (result !== undefined) return result;
    if (now() + everyMs > deadline) return undefined;
    await wait(everyMs);
  }
}
