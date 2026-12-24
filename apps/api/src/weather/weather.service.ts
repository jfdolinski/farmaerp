import { Inject, Injectable, OnApplicationBootstrap } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineCounts, RoutineLog } from '../routines/routine-log.js';
import { dailyUrl, parseDays, parseStations, stationsUrl } from './inmet.js';

const WORKER = { worker: 'weather' };
const TIMEOUT_MS = 30_000;
/** O INMET derruba conexões com frequência: cada pedido é tentado até 3 vezes. */
const ATTEMPTS = 3;

interface Wanted {
  code: string;
  from: string;
  to: string;
}

/** Falha de um pedido ao INMET. A mensagem nunca leva o endereço (o token vai nele). */
class InmetError extends Error {
  constructor(message: string, readonly status: number | null) {
    super(message);
    this.name = 'InmetError';
  }
}

/**
 * Clima por filial: uma vez ao dia, de madrugada (rotina weather), busca no INMET a lista de estações
 * e os dias que faltam das estações em uso pelas filiais, e grava pelo banco (app.weather_put_stations,
 * app.weather_wanted, app.weather_put_days). O painel lê por app.dashboard_weather.
 *
 * INMET_TOKEN: token pedido ao INMET; sem ele a rotina não é ligada (nada sai para o INMET).
 * INMET_URL troca o endereço (testes). WEATHER_WORKER=off desliga a rotina.
 */
@Injectable()
export class WeatherService implements OnApplicationBootstrap {
  /** Trocados nos testes (INMET falso). */
  baseUrl = process.env.INMET_URL?.trim() || 'https://apitempo.inmet.gov.br';
  token: string | null = process.env.INMET_TOKEN?.trim() || null;
  /** Pausa entre as tentativas e entre as estações, para não sobrecarregar o INMET. */
  pauseMs = 500;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    // Sem o token o INMET recusa os dados diários: a rotina fica desligada até INMET_TOKEN ser configurado.
    if (process.env.WEATHER_WORKER === 'off' || !this.token) return;
    this.routines.register('weather', async () => (await this.tick()) ?? undefined);
  }

  private wait(): Promise<void> {
    return new Promise((resolve) => setTimeout(resolve, this.pauseMs));
  }

  /** GET com JSON, até 3 tentativas. Recusa de acesso (401/403) não é tentada de novo. */
  private async get(url: string, what: string): Promise<unknown> {
    let last: InmetError = new InmetError(`INMET não respondeu (${what}).`, null);
    for (let attempt = 1; attempt <= ATTEMPTS; attempt += 1) {
      if (attempt > 1) await this.wait();
      try {
        const response = await fetch(url, { headers: { Accept: 'application/json' }, signal: AbortSignal.timeout(TIMEOUT_MS) });
        if (response.status === 204) return null;
        if (response.status === 401 || response.status === 403) {
          throw new InmetError(
            this.token ? `INMET recusou o token (${response.status}): confira INMET_TOKEN.` : `INMET pede token (${response.status}): configure INMET_TOKEN.`,
            response.status,
          );
        }
        if (!response.ok) {
          last = new InmetError(`INMET respondeu ${response.status} (${what}).`, response.status);
          continue;
        }
        const raw = await response.text();
        if (raw.trim() === '') return null;
        try {
          return JSON.parse(raw) as unknown;
        } catch {
          last = new InmetError(`INMET respondeu fora do formato (${what}).`, response.status);
        }
      } catch (error) {
        if (error instanceof InmetError) throw error;
        // Erro de rede: só o tipo, nunca a mensagem (ela pode trazer o endereço com o token).
        last = new InmetError(`INMET fora do ar ou sem resposta (${what}; ${error instanceof Error ? error.name : 'erro'}).`, null);
      }
    }
    throw last;
  }

  private query<T>(sql: string, params: unknown[]): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x, WORKER);
  }

  /** Uma rodada. Nunca lança: a falha vai para o log e para Plataforma › Rotinas. */
  async tick(): Promise<RoutineCounts | null> {
    if (this.running) return null;
    this.running = true;
    const counts = { read: 0, changed: 0, failed: 0 };
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        // 1. Lista de estações. Se o INMET falhar aqui, segue com as estações já gravadas.
        let failure: Error | null = null;
        try {
          const stations = parseStations(await this.get(stationsUrl(this.baseUrl), 'estações'));
          const saved = await this.query<{ read: number; changed: number }>('SELECT app.weather_put_stations($1::jsonb) AS x', [JSON.stringify(stations)]);
          counts.changed += saved.changed;
        } catch (error) {
          failure = error as Error;
          this.logger.pino.warn({ context: 'WeatherService', reason: failure.message }, 'lista de estações do clima não foi atualizada');
        }

        // 2. Dias que faltam de cada estação em uso.
        const wanted = await this.query<Wanted[]>('SELECT app.weather_wanted(now()) AS x', []);
        let done = 0;
        for (const item of wanted) {
          if (done + counts.failed > 0) await this.wait();
          try {
            const days = parseDays(await this.get(dailyUrl(this.baseUrl, item.code, item.from, item.to, this.token), `estação ${item.code}`));
            const saved = await this.query<{ read: number; changed: number }>('SELECT app.weather_put_days($1, $2::jsonb) AS x', [item.code, JSON.stringify(days)]);
            counts.read += saved.read;
            counts.changed += saved.changed;
            done += 1;
          } catch (error) {
            counts.failed += 1;
            failure = error as Error;
            this.logger.pino.warn({ context: 'WeatherService', station: item.code, reason: failure.message }, 'clima da estação não foi atualizado');
            // Sem acesso, as outras estações também vão falhar: para aqui.
            if (error instanceof InmetError && (error.status === 401 || error.status === 403)) {
              counts.failed += wanted.length - done - counts.failed;
              break;
            }
          }
        }
        // Falha só quando nada veio: estação fora do ar num dia é comum e a vizinha cobre.
        if (failure && done === 0) failRoutine(failure.message);
        if (counts.changed > 0) this.logger.pino.info({ context: 'WeatherService', ...counts }, 'clima atualizado');
        return counts;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'WeatherService', err: error }, 'falha na rotina do clima');
      failRoutine(error);
      return null;
    } finally {
      this.running = false;
    }
  }
}
