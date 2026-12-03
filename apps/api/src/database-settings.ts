import pg from 'pg';

type Env = Record<string, string | undefined>;

/** Número inteiro de uma variável de ambiente, dentro de um intervalo; fora dele ou sem valor, o padrão. */
function intSetting(value: string | undefined, fallback: number, min: number, max: number): number {
  if (value === undefined || value.trim() === '') return fallback;
  const parsed = Number(value);
  return Number.isInteger(parsed) && parsed >= min && parsed <= max ? parsed : fallback;
}

/**
 * Conexões da API com o banco (DB_POOL_MAX). O padrão do driver é 10, pouco para as requisições e
 * as rotinas de fundo juntas. Some todas as instâncias da API antes de aumentar: o Postgres aceita
 * 100 conexões por padrão.
 */
export const poolMax = (env: Env = process.env): number => intSetting(env.DB_POOL_MAX, 20, 2, 200);

/**
 * Tempo máximo de uma consulta feita por uma requisição, em milissegundos (DB_STATEMENT_TIMEOUT_MS).
 * Passado o tempo, o banco cancela a consulta e libera a conexão (erro FA008). O padrão, 2 minutos,
 * fica acima do maior tempo que a retaguarda e o PDV esperam por uma resposta. 0 desliga. As rotinas de fundo não
 * têm esse limite: a atualização do painel e as importações demoram de propósito.
 */
export const statementTimeoutMs = (env: Env = process.env): number =>
  intSetting(env.DB_STATEMENT_TIMEOUT_MS, 120_000, 0, 3_600_000);

/**
 * Tempo máximo de uma transação aberta e parada, em milissegundos (DB_IDLE_TX_TIMEOUT_MS): uma
 * conexão esquecida no meio de uma transação não fica presa para sempre. 0 desliga.
 */
export const idleTransactionTimeoutMs = (env: Env = process.env): number =>
  intSetting(env.DB_IDLE_TX_TIMEOUT_MS, 300_000, 0, 3_600_000);

export interface TransactionContext {
  userId: string;
  traceId: string;
  terminalId: string;
  worker: string;
  environment: string;
  /** O próprio banco recusa qualquer alteração (a plataforma vendo um cliente). */
  readOnly?: boolean;
  /** 0: sem limite (rotinas de fundo). */
  statementTimeoutMs: number;
}

/**
 * Abre a transação e define o contexto numa ida só ao banco (eram duas: BEGIN e depois o contexto).
 * Num comando com várias instruções não há parâmetros, então cada valor entra como literal escapado.
 * Os valores valem só nesta transação (set_config local): é seguro com pool.
 */
export function beginStatement(context: TransactionContext): string {
  const literal = pg.escapeLiteral;
  const settings: [string, string][] = [
    ['app.user_id', context.userId],
    ['app.trace_id', context.traceId],
    ['app.terminal_id', context.terminalId],
    ['application_name', context.traceId ? `api:${context.traceId}` : 'api'],
    ['app.worker', context.worker],
    // O ambiente (APP_ENV) vai junto: a nota simulada só entra fora da produção.
    ['app.environment', context.environment],
    ['statement_timeout', String(context.statementTimeoutMs)],
  ];
  const calls = settings.map(([name, value]) => `set_config(${literal(name)}, ${literal(value)}, true)`);
  return `BEGIN${context.readOnly ? ' READ ONLY' : ''}; SELECT ${calls.join(', ')}`;
}
