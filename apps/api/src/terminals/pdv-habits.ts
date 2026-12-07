import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';

/** A rotina olha de hora em hora; o banco calcula uma vez por dia (fuso de São Paulo). */
const TICK_MS = 60 * 60 * 1000;

/**
 * Hábitos de cada usuário no PDV (ordem das formas de pagamento pelo uso nos últimos 30 dias),
 * calculados pelo banco uma vez por dia e descidos com os dados do usuário. A regra está toda no banco
 * (app.refresh_user_pdv_habits); aqui só o relógio.
 */
@Injectable()
export class PdvHabitsRefreshService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private first: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.HABITS_WORKER === 'off') return;
    this.first = setTimeout(() => void this.tick(), 60_000);
    this.first.unref();
    this.timer = setInterval(() => void this.tick(), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
    if (this.first) clearTimeout(this.first);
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
      return null;
    } finally {
      this.running = false;
    }
  }
}
