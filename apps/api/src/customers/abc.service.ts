import { Inject, Injectable, OnApplicationBootstrap } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/**
 * Curva ABC de clientes e de produtos: uma vez ao dia, de madrugada (rotina customer_abc), roda as curvas
 * que venceram em cada filial (cada curva tem o seu intervalo). Na primeira rodada, a filial sem parâmetros
 * calcula todas com os padrões. ABC_WORKER=off desliga.
 */
@Injectable()
export class AbcService implements OnApplicationBootstrap {
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.ABC_WORKER === 'off') return;
    this.routines.register('customer_abc', async () => {
      const result = await this.tick();
      return result ? { read: result.runs, changed: result.changed } : undefined;
    });
  }

  /** Uma rodada. Nunca lança. */
  async tick(): Promise<{ runs: number; changed: number } | null> {
    if (this.running) return null;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const result = await this.database.withContext(
          async (client) => {
            const customers = (await client.query<{ r: { runs: number; changed: number } }>('SELECT app.abc_run_due(now()) AS r')).rows[0].r;
            const products = (await client.query<{ r: { runs: number; changed: number } }>('SELECT app.product_abc_run_due(now()) AS r')).rows[0].r;
            return { runs: customers.runs + products.runs, changed: customers.changed + products.changed };
          },
          { worker: 'abc' },
        );
        if (result.runs > 0) this.logger.pino.info({ context: 'AbcService', ...result }, 'curva ABC recalculada');
        return result;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'AbcService', err: error }, 'falha no recálculo da curva ABC');
      failRoutine(error);
      return null;
    } finally {
      this.running = false;
    }
  }
}
