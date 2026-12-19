import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService, DbClient } from '../database.service.js';
import { open, seal } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { PBM_CONNECTORS, PbmCall, PbmConnector, PbmItemRequest } from './pbm-connector.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';

interface Context {
  program_id: string;
  branch_id: string;
  connector: string;
  encrypted_credentials: Buffer | null;
}

interface ActionContext extends Context {
  id: string;
  status: string;
  external_id: string;
  expires_at: Date;
  sale_id: string | null;
}

/** A rotina do PBM roda a cada 5 minutos: expira o que venceu e envia os estornos pendentes. */
const TICK_MS = 5 * 60 * 1000;

interface Expired {
  id: string;
  program_id: string;
  branch_id: string;
  external_id: string;
  connector: string;
  encrypted_credentials: Buffer | null;
}

interface Reversal extends Expired {
  kind: 'cancel' | 'return';
  items: { product_id: string; quantity: string | number }[] | null;
}

/** Contexto do cifrado dos dados de acesso: o mesmo cifrado copiado para outro programa ou filial não abre. */
const credentialsContext = (programId: string, branchId: string) => `pbm:${programId}:${branchId}`;

/**
 * PBM pela central: o caixa pede, a API chama o conector do programa com os dados de acesso da filial
 * (abertos só na memória) e o banco registra. Duas fases: autoriza ao aplicar, confirma depois do
 * pagamento; a venda que não acontece desfaz. O documento do beneficiário nunca vai para o log.
 */
@Injectable()
export class PbmService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.PBM_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('pbm', () => this.tick(), (r) => ({ changed: r.expired + r.reversed })), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /**
   * Rodada da rotina: expira as autorizações vencidas sem venda (e avisa o programa, se der) e envia
   * os estornos pendentes; o resultado de cada estorno vai para o banco. Nunca lança.
   */
  async tick(): Promise<{ expired: number; reversed: number }> {
    if (this.running) return { expired: 0, reversed: 0 };
    this.running = true;
    let expired = 0;
    let reversed = 0;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const due = await this.database.withContext(
          async (client) => (await client.query<Expired>('SELECT * FROM app.pbm_expire_due(50)')).rows,
          { worker: 'pbm' },
        );
        for (const row of due) {
          expired += 1;
          await this.connector(row).undo(this.call(row), row.external_id, 'Autorização expirada sem venda').catch((error: unknown) =>
            this.logger.pino.warn({ context: 'PbmService', authorizationId: row.id, err: error }, 'PBM: aviso de expiração não chegou ao programa'),
          );
        }
        const reversals = await this.database.withContext(
          async (client) => (await client.query<Reversal>('SELECT * FROM app.pbm_claim_reversals(20)')).rows,
          { worker: 'pbm' },
        );
        for (const row of reversals) {
          let error: string | null = null;
          try {
            const items = (row.items ?? []).map((item) => ({ productId: item.product_id, quantity: Number(item.quantity) }));
            await this.connector(row).refund(this.call(row), row.external_id, items, row.kind === 'cancel' ? 'Venda cancelada' : 'Devolução');
            reversed += 1;
          } catch (cause) {
            error = cause instanceof AppError ? cause.code : 'FA797';
            this.logger.pino.warn({ context: 'PbmService', reversalId: row.id, code: error, err: cause }, 'PBM: estorno não concluído');
            countRoutine({ failed: 1 });
          }
          await this.database.withContext(
            (client) => client.query('SELECT app.pbm_reversal_result($1, $2, $3)', [row.id, error === null, error]),
            { worker: 'pbm' },
          );
        }
        if (due.length > 0 || reversals.length > 0) {
          this.logger.pino.info({ context: 'PbmService', expired, reversals: reversals.length, reversed }, 'rotina do PBM');
        }
      });
    } catch (error) {
      this.logger.pino.error({ context: 'PbmService', err: error }, 'falha na rotina do PBM');
      failRoutine(error);
    } finally {
      this.running = false;
    }
    return { expired, reversed };
  }

  private connector(context: Pick<Context, 'connector'>): PbmConnector {
    const connector = PBM_CONNECTORS[context.connector];
    if (!connector) throw new AppError('FA793', { cause: new Error(`conector ${context.connector} sem implementação`) });
    return connector;
  }

  private call(context: Pick<Context, 'program_id' | 'branch_id' | 'encrypted_credentials'>): PbmCall {
    const credentials = context.encrypted_credentials
      ? (JSON.parse(open(context.encrypted_credentials, credentialsContext(context.program_id, context.branch_id)).toString('utf8')) as Record<string, string>)
      : null;
    return {
      credentials,
      testRules: async (productIds) => {
        const rows = await this.database.withContext(async (client: DbClient) =>
          (await client.query<{ product_id: string; discount_percent: string }>(
            'SELECT * FROM app.terminal_pbm_test_rules($1, $2)', [context.program_id, productIds],
          )).rows,
        );
        return new Map(rows.map((row) => [row.product_id, Number(row.discount_percent)]));
      },
    };
  }

  /** Grava os dados de acesso da filial, cifrados (a retaguarda nunca lê de volta). */
  async setCredentials(programId: string, branchId: string, credentials: Record<string, string>): Promise<void> {
    const sealed = seal(Buffer.from(JSON.stringify(credentials), 'utf8'), credentialsContext(programId, branchId));
    await this.database.withContext((client) =>
      client.query('SELECT app.set_pbm_branch_credentials($1, $2, $3)', [programId, branchId, sealed]),
    );
  }

  /** Consulta o programa e registra a autorização com o preço de cada item aceito. */
  async authorize(programId: string, beneficiary: string, items: PbmItemRequest[]) {
    const context = await this.database.withContext(async (client) =>
      (await client.query<Context>('SELECT * FROM app.terminal_pbm_context($1)', [programId])).rows[0],
    );
    const connector = this.connector(context);
    const call = this.call(context);
    const quote = await connector.authorize(call, beneficiary, items);
    try {
      const registered = await this.database.withContext(async (client) =>
        (await client.query<{ r: Record<string, unknown> }>('SELECT app.terminal_pbm_register($1, $2::jsonb) AS r', [programId, JSON.stringify({
          beneficiary, external_id: quote.externalId,
          items: quote.items.map((item) => ({ product_id: item.productId, quantity: item.quantity, list_price: item.listPrice, pbm_price: item.pbmPrice })),
        })])).rows[0].r,
      );
      this.logger.pino.info({ context: 'PbmService', programId, authorizationId: registered.id, items: quote.items.length }, 'PBM autorizado');
      return { ...registered, externalId: quote.externalId, items: quote.items };
    } catch (error) {
      // O programa autorizou, mas o registro falhou: desfaz lá para não deixar benefício solto.
      await connector.undo(call, quote.externalId, 'Falha ao registrar na central').catch((cause: unknown) =>
        this.logger.pino.warn({ context: 'PbmService', programId, err: cause }, 'PBM: desfazer depois da falha não concluiu'),
      );
      throw error;
    }
  }

  private actionContext(id: string): Promise<ActionContext> {
    return this.database.withContext(async (client) =>
      (await client.query<ActionContext>('SELECT * FROM app.terminal_pbm_action_context($1)', [id])).rows[0],
    );
  }

  /** Confirma no programa e registra a venda. Repetido com a mesma venda: já está feito. */
  async confirm(id: string, saleId: string): Promise<{ status: string }> {
    const context = await this.actionContext(id);
    if (context.status === 'confirmed' && context.sale_id === saleId) return { status: 'confirmed' };
    if (context.status !== 'authorized' || context.expires_at.getTime() < Date.now()) {
      throw new AppError('FA795', { detail: `Autorização em ${context.status}.` });
    }
    await this.connector(context).confirm(this.call(context), context.external_id, saleId);
    const status = await this.database.withContext(async (client) =>
      (await client.query<{ s: string }>('SELECT app.terminal_pbm_confirm($1, $2) AS s', [id, saleId])).rows[0].s,
    );
    this.logger.pino.info({ context: 'PbmService', authorizationId: id }, 'PBM confirmado');
    return { status };
  }

  /** Desfaz no programa a autorização da venda que não aconteceu. Repetido: já está feito. */
  async undo(id: string, reason: string): Promise<{ status: string }> {
    const context = await this.actionContext(id);
    if (context.status === 'undone' || context.status === 'expired') return { status: context.status };
    if (context.status !== 'authorized') throw new AppError('FA795', { detail: `Autorização em ${context.status}.` });
    await this.connector(context).undo(this.call(context), context.external_id, reason);
    const status = await this.database.withContext(async (client) =>
      (await client.query<{ s: string }>('SELECT app.terminal_pbm_undo($1, $2) AS s', [id, reason])).rows[0].s,
    );
    return { status };
  }
}
