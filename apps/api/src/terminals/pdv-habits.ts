import { Inject, Injectable, OnApplicationBootstrap } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/**
 * Hábitos de cada usuário no PDV (ordem das formas de pagamento pelo uso nos últimos 30 dias),
 * calculados pelo banco uma vez por dia e descidos com os dados do usuário. A regra está toda no banco
 * (app.refresh_user_pdv_habits); aqui só o relógio.
 */
@Injectable()
export class PdvHabitsRefreshService implements OnApplicationBootstrap {
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.HABITS_WORKER === 'off') return;
    this.routines.register('pdv_habits', async () => ({ changed: (await this.tick()) ?? 0 }));
  }

  /** Uma passada. Nunca lança; devolve as pessoas que mudaram (ou null quando o dia já foi calculado). */
  async tick(): Promise<number | null> {
    if (this.running) return null;
    this.running = true;
    try {
      const result = await runWithContext({ traceId: uuidv7() }, () =>
        this.database.withContext(
          (client) => client.query<{ changed: number | null }>('SELECT app.refresh_user_pdv_habits() AS changed'),
          { worker: 'habits' },
        ),
      );
      const changed = result.rows[0]?.changed ?? null;
      if (changed !== null) this.logger.pino.info({ context: 'PdvHabitsRefreshService', changed }, 'hábitos do PDV calculados');
      return changed;
    } catch (error) {
      this.logger.pino.error({ context: 'PdvHabitsRefreshService', err: error }, 'falha ao calcular os hábitos do PDV');
      failRoutine(error);
      return null;
    } finally {
      this.running = false;
    }
  }
}
