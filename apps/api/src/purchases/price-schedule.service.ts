import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';

const TICK_MS = 5 * 60_000;

/**
 * Preços agendados na atualização de preços da entrada: a cada 5 minutos pede ao banco que aplique
 * os agendamentos que venceram (o dia muda às 0h de Brasília). Cada um roda com o usuário que agendou.
 * PRICE_WORKER=off desliga.
 */
@Injectable()
export class PriceScheduleService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.PRICE_WORKER === 'off') return;
    setTimeout(() => void this.tick(), 50_000).unref();
    this.timer = setInterval(() => void this.tick(), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada: quantos preços agendados foram aplicados. Nunca lança. */
  async tick(): Promise<number | null> {
    if (this.running) return null;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const applied = await this.database.withContext(
          async (client) =>
            (await client.query<{ n: number }>(
              "SELECT app.apply_scheduled_purchase_prices((now() AT TIME ZONE 'America/Sao_Paulo')::date) AS n",
            )).rows[0].n,
          { worker: 'prices' },
        );
        if (applied > 0) this.logger.pino.info({ context: 'PriceScheduleService', applied }, 'preços agendados aplicados');
        return applied;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'PriceScheduleService', err: error }, 'falha na aplicação dos preços agendados');
      return null;
    } finally {
      this.running = false;
    }
  }
}
