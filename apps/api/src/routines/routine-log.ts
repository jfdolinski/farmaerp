import { AsyncLocalStorage } from 'node:async_hooks';
import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { codeFromDbError } from '@farmaerp/error-catalog';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { serializeError } from '../observability/sanitize.js';

/** Números de uma execução: registros lidos, alterados e recusados. */
export interface RoutineCounts {
  read?: number;
  changed?: number;
  failed?: number;
}

interface Round {
  read: number | null;
  changed: number | null;
  failed: number | null;
  error: unknown;
  broken: boolean;
}

const rounds = new AsyncLocalStorage<Round>();
const WORKER = { worker: 'routines' };
/** De quanto em quanto tempo as rotinas diárias perguntam ao banco se é a hora. */
const CHECK_MS = 5 * 60_000;
const FIRST_CHECK_MS = 60_000;
/** O sinal de vida da rotina contínua é gravado no máximo a cada 5 minutos. */
const SEEN_MS = 5 * 60_000;

const add = (round: Round, counts: RoutineCounts): void => {
  for (const key of ['read', 'changed', 'failed'] as const) {
    const value = counts[key];
    if (typeof value === 'number' && Number.isFinite(value)) round[key] = (round[key] ?? 0) + value;
  }
};

/** Dentro de uma execução registrada: soma registros lidos, alterados e recusados. Fora dela, nada faz. */
export function countRoutine(counts: RoutineCounts): void {
  const round = rounds.getStore();
  if (round) add(round, counts);
}

/**
 * Dentro de uma execução registrada: a rodada não terminou. As rotinas nunca lançam (escrevem no log
 * e seguem); o catch delas chama esta função para a falha aparecer em Plataforma › Rotinas.
 */
export function failRoutine(error: unknown): void {
  const round = rounds.getStore();
  if (!round || round.broken) return;
  round.broken = true;
  round.error = error;
}

/** Código do catálogo e texto técnico de uma falha, sem dado pessoal (mesmas regras do log). */
function describe(error: unknown): { code: string | null; message: string | null } {
  if (typeof error === 'string') return { code: null, message: error.slice(0, 500) };
  const code = error instanceof AppError ? error.code : codeFromDbError(error);
  const safe = serializeError(error) as { type?: unknown; message?: unknown } | null;
  const text = safe && typeof safe === 'object' && typeof safe.message === 'string' ? safe.message : 'Falha sem descrição.';
  const type = safe && typeof safe === 'object' && typeof safe.type === 'string' && safe.type !== 'Error' ? `${safe.type}: ` : '';
  return { code: code && /^FA\d{3}$/.test(code) ? code : null, message: `${type}${text}`.slice(0, 500) };
}

type DailyJob = () => Promise<RoutineCounts | void>;

/**
 * Registro das execuções das rotinas automáticas (Plataforma › Rotinas).
 *
 * - Rotina diária: cada serviço cadastra a sua (register); aqui um relógio só pergunta ao banco, de 5
 *   em 5 minutos, se é a hora de cada uma (app.routine_claim: uma vez por dia, de madrugada, ou assim
 *   que a API voltar). Roda uma depois da outra. "Executar agora" passa pelo mesmo caminho.
 * - Rotina contínua (filas): o serviço mantém o relógio dele e chama track a cada rodada; só a rodada
 *   que fez alguma coisa ou falhou vira linha, o resto é sinal de vida.
 * Nada aqui lança para a rotina: falha ao registrar vai para o log e a rotina segue.
 */
@Injectable()
export class RoutineLog implements OnApplicationBootstrap, OnModuleDestroy {
  private readonly jobs = new Map<string, DailyJob>();
  private readonly seenAt = new Map<string, number>();
  private timers: NodeJS.Timeout[] = [];
  private checking = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.ROUTINES_WORKER === 'off') return;
    const first = setTimeout(() => void this.checkDaily(), FIRST_CHECK_MS);
    const timer = setInterval(() => void this.checkDaily(), CHECK_MS);
    first.unref();
    timer.unref();
    this.timers = [first, timer];
  }

  onModuleDestroy(): void {
    for (const timer of this.timers) clearTimeout(timer);
  }

  /** Cadastra o trabalho de uma rotina diária. Devolve os números; falha é lançada ou avisada com failRoutine. */
  register(code: string, job: DailyJob): void {
    this.jobs.set(code, job);
  }

  private query<T>(sql: string, params: unknown[]): Promise<T> {
    return runWithContext({ traceId: uuidv7() }, () =>
      this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x, WORKER),
    );
  }

  /** Uma passada pelas rotinas diárias cadastradas, uma depois da outra. Nunca lança. */
  async checkDaily(): Promise<void> {
    if (this.checking) return;
    this.checking = true;
    try {
      for (const code of this.jobs.keys()) {
        try {
          await this.daily(code, 'schedule');
        } catch (error) {
          this.logger.pino.error({ context: 'RoutineLog', routine: code, err: error }, 'falha ao conferir a rotina diária');
        }
      }
    } finally {
      this.checking = false;
    }
  }

  /** "Executar agora": começa em segundo plano. Recusa a rotina que não roda aqui (FA006) ou que já está rodando (FA008). */
  async runNow(code: string): Promise<void> {
    if (!this.jobs.has(code)) throw new AppError('FA006');
    const runId = await this.query<string | null>("SELECT app.routine_claim($1, 'manual') AS x", [code]);
    if (!runId) throw new AppError('FA008');
    this.lastManual = this.execute(code, runId);
  }

  /** Última execução pedida pela tela (para os testes esperarem). */
  lastManual: Promise<unknown> = Promise.resolve();

  /** Abre a execução no banco (se for a hora) e roda. Devolve se rodou. */
  async daily(code: string, trigger: 'schedule' | 'manual'): Promise<'skipped' | 'ok' | 'failed'> {
    if (!this.jobs.has(code)) return 'skipped';
    const runId = await this.query<string | null>('SELECT app.routine_claim($1, $2) AS x', [code, trigger]);
    if (!runId) return 'skipped';
    return this.execute(code, runId);
  }

  private async execute(code: string, runId: string): Promise<'ok' | 'failed'> {
    const round: Round = { read: null, changed: null, failed: null, error: null, broken: false };
    try {
      const counts = await rounds.run(round, this.jobs.get(code)!);
      if (counts) add(round, counts);
    } catch (error) {
      this.logger.pino.error({ context: 'RoutineLog', routine: code, err: error }, 'falha na rotina diária');
      if (!round.broken) {
        round.broken = true;
        round.error = error;
      }
    }
    const failure = round.broken ? describe(round.error) : { code: null, message: null };
    try {
      await this.query('SELECT app.routine_finish($1, $2, $3::jsonb, $4, $5) AS x', [
        runId, round.broken, JSON.stringify({ read: round.read, changed: round.changed, failed: round.failed }), failure.code, failure.message,
      ]);
    } catch (error) {
      this.logger.pino.error({ context: 'RoutineLog', routine: code, err: error }, 'execução da rotina não foi registrada');
    }
    return round.broken ? 'failed' : 'ok';
  }

  /**
   * Uma rodada de rotina contínua. Devolve o que a rodada devolveu; counts tira os números dele (a
   * rodada também pode somar com countRoutine). Nunca lança por causa do registro.
   */
  async track<T>(code: string, job: () => Promise<T>, counts?: (result: T) => RoutineCounts | null | undefined): Promise<T> {
    const started = new Date();
    const round: Round = { read: null, changed: null, failed: null, error: null, broken: false };
    let result: T;
    try {
      result = await rounds.run(round, job);
      const extra = counts ? counts(result) : null;
      if (extra) add(round, extra);
    } catch (error) {
      await this.record(code, started, { ...round, broken: true, error: round.broken ? round.error : error });
      throw error;
    }
    await this.record(code, started, round);
    return result;
  }

  private async record(code: string, started: Date, round: Round): Promise<void> {
    try {
      if (round.broken || (round.changed ?? 0) + (round.failed ?? 0) > 0) {
        const failure = round.broken ? describe(round.error) : { code: null, message: null };
        await this.query('SELECT app.routine_record($1, $2, $3, $4::jsonb, $5, $6) AS x', [
          code, started, round.broken, JSON.stringify({ read: round.read, changed: round.changed, failed: round.failed }), failure.code, failure.message,
        ]);
        this.seenAt.set(code, Date.now());
      } else if (Date.now() - (this.seenAt.get(code) ?? 0) >= SEEN_MS) {
        this.seenAt.set(code, Date.now());
        await this.query('SELECT app.routine_seen($1) AS x', [code]);
      }
    } catch (error) {
      this.logger.pino.error({ context: 'RoutineLog', routine: code, err: error }, 'rodada da rotina não foi registrada');
    }
  }
}
