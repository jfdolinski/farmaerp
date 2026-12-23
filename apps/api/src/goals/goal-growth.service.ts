import { Inject, Injectable, OnApplicationBootstrap } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/**
 * Metas automáticas pelo crescimento padrão: uma vez ao dia, de madrugada (rotina sales_goals), cria as
 * metas que faltam no mês e, até o dia 3, refaz as automáticas. As regras ficam no banco
 * (app.goal_run_due). GOALS_WORKER=off desliga.
 */
@Injectable()
export class GoalGrowthService implements OnApplicationBootstrap {
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.GOALS_WORKER === 'off') return;
    this.routines.register('sales_goals', async () => {
      const result = await this.tick();
      return result ? { read: result.groups, changed: result.changed } : undefined;
    });
  }

  /** Uma rodada. Nunca lança. */
  async tick(): Promise<{ groups: number; changed: number } | null> {
    if (this.running) return null;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const result = await this.database.withContext(
          async (client) => (await client.query<{ r: { groups: number; changed: number } }>('SELECT app.goal_run_due(now()) AS r')).rows[0].r,
          { worker: 'goals' },
        );
        if (result.changed > 0) this.logger.pino.info({ context: 'GoalGrowthService', ...result }, 'metas automáticas gravadas');
        return result;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'GoalGrowthService', err: error }, 'falha nas metas automáticas');
      failRoutine(error);
      return null;
    } finally {
      this.running = false;
    }
  }
}
