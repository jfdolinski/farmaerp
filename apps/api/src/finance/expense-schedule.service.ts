import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';

const TICK_MS = 60 * 60_000;

/**
 * Despesas programadas: de hora em hora pede ao banco as despesas do mês que ainda faltam (o banco
 * gera uma vez só por programação e mês, com antecedência do vencimento). EXPENSE_WORKER=off desliga.
 */
@Injectable()
export class ExpenseScheduleService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.EXPENSE_WORKER === 'off') return;
    // Primeira rodada logo depois de subir; depois, de hora em hora.
    setTimeout(() => void this.tick(), 45_000).unref();
    this.timer = setInterval(() => void this.tick(), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada: quantas despesas foram geradas. Nunca lança. */
  async tick(): Promise<number | null> {
    if (this.running) return null;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const generated = await this.database.withContext(
          async (client) =>
            (await client.query<{ n: number }>(
              "SELECT app.generate_scheduled_expenses((now() AT TIME ZONE 'America/Sao_Paulo')::date) AS n",
            )).rows[0].n,
          { worker: 'expenses' },
        );
        if (generated > 0) this.logger.pino.info({ context: 'ExpenseScheduleService', generated }, 'despesas programadas geradas');
        return generated;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'ExpenseScheduleService', err: error }, 'falha na geração das despesas programadas');
      return null;
    } finally {
      this.running = false;
    }
  }
}
