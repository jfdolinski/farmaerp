export interface SlowRoute {
  method: string;
  route: string;
  requests: number;
  average_ms: number;
  max_ms: number;
  total_ms: number;
  clients: number;
  days: number;
  last_at: string;
}

export interface SlowClient {
  group_id: string;
  name: string;
  requests: number;
  routes: number;
  max_ms: number;
  last_at: string;
}

export interface SlowBoard {
  from: string;
  to: string;
  since: string | null;
  routes: SlowRoute[];
  clients: SlowClient[];
}

/** Tempo para ler: 1,2 s; a partir de um minuto, 1 min 05 s. */
export function secondsText(ms: number): string {
  if (ms < 60_000) return `${(ms / 1000).toLocaleString("pt-BR", { minimumFractionDigits: 1, maximumFractionDigits: 1 })} s`;
  const seconds = Math.round(ms / 1000);
  return `${Math.floor(seconds / 60)} min ${String(seconds % 60).padStart(2, "0")} s`;
}

const ACTIONS: Record<string, string> = { GET: "Consulta", POST: "Gravação", PUT: "Gravação", PATCH: "Alteração", DELETE: "Exclusão" };

/** O que a rota faz, para quem não lê o método. */
export const actionText = (method: string) => ACTIONS[method] ?? method;

/** A retaguarda corta a chamada em 10 s: a partir daí a pessoa viu erro, não só demora. */
export const TIMEOUT_MS = 10_000;

/** Quantas rotas passaram do corte da retaguarda no período. */
export const timedOut = (routes: SlowRoute[]) => routes.filter((row) => row.max_ms >= TIMEOUT_MS).length;
