// Reenvio de várias notas à Sefaz pela central: uma nota por vez, com parada e resumo. Só a lógica; a tela fica em
// resend-panel.tsx.

/** Notas por vez: cada ida à Sefaz pode levar 30 segundos ou mais. */
export const CENTRAL_LIMIT = 100;
/** Falhas seguidas por falta de resposta que encerram o envio (a Sefaz deve estar fora). */
export const DOWN_LIMIT = 3;

export interface BatchNote {
  id: string;
  /** Como a nota aparece no resultado ("NFC-e 1/1234"). */
  name: string;
}

/** O que a rota de reenvio devolveu para uma nota. */
export interface StepAnswer {
  status?: string;
  reason?: string;
  error?: { code: string; message: string };
}

export type Outcome = "authorized" | "rejected" | "unavailable" | "skipped" | "failed";

export interface NoteResult extends BatchNote {
  outcome: Outcome;
  text: string;
}

/** done: passou por todas; stopped: a pessoa parou; down: a Sefaz não responde; denied: não pode continuar. */
export type BatchEnd = "done" | "stopped" | "down" | "denied";

/** Erros que valem para qualquer nota: continuar daria a mesma resposta em todas. */
const DENIED = new Set(["FA009", "FA402", "FA403", "FA523", "FA529"]);
/** Outra pessoa ou a rotina está enviando, ou a nota já se resolveu enquanto a lista estava aberta. */
const SKIPPED = new Set(["FA395", "FA753", "FA787"]);

export function readAnswer(answer: StepAnswer): { outcome: Outcome; text: string; denied: boolean } {
  const { error, status, reason } = answer;
  if (error) {
    if (error.code === "FA001") {
      return { outcome: "unavailable", text: "Sem resposta a tempo: a Sefaz pode ter recebido. Consulte a nota antes de tentar de novo.", denied: false };
    }
    return { outcome: SKIPPED.has(error.code) ? "skipped" : "failed", text: `${error.message} (${error.code})`, denied: DENIED.has(error.code) };
  }
  const detail = reason ? `: ${reason}` : ".";
  if (status === "authorized") return { outcome: "authorized", text: "Autorizada.", denied: false };
  if (status === "rejected") return { outcome: "rejected", text: `Recusada de novo${detail}`, denied: false };
  if (status === "canceled") return { outcome: "failed", text: "A Sefaz mostra a nota cancelada: use Consultar na Sefaz.", denied: false };
  // O motivo já é uma frase inteira ("Sem resposta da Sefaz.").
  return { outcome: "unavailable", text: reason || "Sem resposta da Sefaz.", denied: false };
}

/**
 * Envia as notas em sequência. Para quando a pessoa pede (depois da nota que está no caminho), quando a
 * Sefaz não responde DOWN_LIMIT vezes seguidas ou quando o erro vale para todas.
 */
export async function runBatch(
  notes: readonly BatchNote[],
  { send, onResult, shouldStop }: { send: (id: string) => Promise<StepAnswer>; onResult: (result: NoteResult) => void; shouldStop: () => boolean },
): Promise<{ results: NoteResult[]; end: BatchEnd }> {
  const results: NoteResult[] = [];
  const queue = notes.slice(0, CENTRAL_LIMIT);
  let down = 0;
  for (const note of queue) {
    if (shouldStop()) return { results, end: "stopped" };
    // A própria retaguarda não respondeu: vale como sem resposta.
    const answer = await send(note.id).catch((): StepAnswer => ({ error: { code: "FA001", message: "" } }));
    const { outcome, text, denied } = readAnswer(answer);
    const result = { ...note, outcome, text };
    results.push(result);
    onResult(result);
    if (denied) return { results, end: "denied" };
    if (outcome === "unavailable") down += 1;
    // Só quem falou com a Sefaz zera a conta.
    else if (outcome === "authorized" || outcome === "rejected") down = 0;
    if (down >= DOWN_LIMIT && results.length < queue.length) return { results, end: "down" };
  }
  return { results, end: "done" };
}

const plural = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;

/** Resumo do fim, em uma linha. */
export function batchSummary(results: readonly NoteResult[], total: number): string {
  const count = (outcome: Outcome) => results.filter((r) => r.outcome === outcome).length;
  const left = total - results.length;
  const parts = [
    plural(count("authorized"), "autorizada", "autorizadas"),
    count("rejected") > 0 && plural(count("rejected"), "recusada", "recusadas"),
    count("unavailable") > 0 && `${count("unavailable")} sem resposta`,
    count("skipped") > 0 && plural(count("skipped"), "não precisava ou já estava em andamento", "não precisavam ou já estavam em andamento"),
    count("failed") > 0 && `${count("failed")} com erro`,
    left > 0 && plural(left, "não enviada", "não enviadas"),
  ];
  return `${parts.filter(Boolean).join(", ")}.`;
}

export const END_TEXT: Record<BatchEnd, string> = {
  done: "Reenvio concluído.",
  stopped: "Reenvio parado a pedido.",
  down: `Reenvio interrompido: a Sefaz não respondeu ${DOWN_LIMIT} vezes seguidas e deve estar fora do ar. Tente de novo mais tarde.`,
  denied: "Reenvio interrompido: este erro valeria para todas as notas.",
};

/** Pergunta antes de enviar, com o aviso das recusadas. */
export function confirmText(total: number, rejected: number): string {
  const lines = [
    `Reenviar ${plural(total, "nota", "notas")} à Sefaz?`,
    "Vai uma por vez, com o mesmo XML que o caixa assinou, e pode demorar. Deixe esta tela aberta até o fim.",
  ];
  if (rejected > 0) {
    lines.push(
      `${plural(rejected, "já foi recusada", "já foram recusadas")}: a nota recusada costuma precisar ser refeita pelo caixa. Para isso, use Vendas › Pedir ao caixa reenviar.`,
    );
  }
  return lines.join("\n\n");
}
