import { Inject, Injectable, OnApplicationBootstrap } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/**
 * Despesas programadas: uma vez ao dia, de madrugada (rotina scheduled_expenses), pede ao banco as despesas do mês que ainda faltam (o banco
 * gera uma vez só por programação e mês, com antecedência do vencimento). EXPENSE_WORKER=off desliga.
 */
@Injectable()
export class ExpenseScheduleService implements OnApplicationBootstrap {
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.EXPENSE_WORKER === 'off') return;
    this.routines.register('scheduled_expenses', async () => ({ changed: (await this.tick()) ?? 0 }));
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
      failRoutine(error);
      return null;
    } finally {
      this.running = false;
    }
  }
}
