import { Inject, Injectable, OnApplicationBootstrap } from '@nestjs/common';
import { createWriteStream } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable, Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineCounts, RoutineLog } from '../routines/routine-log.js';
import { dailyUrl, parseDays, parseStations, stationsUrl } from './inmet.js';
import { archiveUrl, parseArchiveCsv, readArchive } from './inmet-archive.js';

const WORKER = { worker: 'weather' };
const TIMEOUT_MS = 30_000;
/** O INMET derruba conexões com frequência: cada pedido é tentado até 3 vezes. */
const ATTEMPTS = 3;
/** Pacote anual: cerca de 90 MB. O download tem prazo e teto próprios. */
const ARCHIVE_TIMEOUT_MS = 15 * 60_000;
const ARCHIVE_MAX_BYTES = 600 * 1024 * 1024;
/** O painel compara até 400 dias: os pacotes lidos são os dos anos desse intervalo. */
const ARCHIVE_DAYS = 400;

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
 * e o clima das estações em uso pelas filiais, e grava pelo banco. O painel lê por app.dashboard_weather.
 * Os dias vêm de duas fontes:
 * - pacotes anuais abertos (portal do INMET, sem token): um ZIP por ano com todas as estações, que o
 *   INMET republica de tempos em tempos. Só é baixado quando mudou ou quando há estação nova em uso
 *   (app.weather_archive_wanted); dá o histórico, com atraso de semanas;
 * - API com token (INMET_TOKEN): os dias recentes, até ontem (app.weather_wanted). Sem o token, este
 *   passo é pulado.
 *
 * INMET_URL e INMET_ARCHIVE_URL trocam os endereços (testes). WEATHER_WORKER=off desliga a rotina.
 */
@Injectable()
export class WeatherService implements OnApplicationBootstrap {
  /** Trocados nos testes (INMET falso). */
  baseUrl = process.env.INMET_URL?.trim() || 'https://apitempo.inmet.gov.br';
  archiveBaseUrl = process.env.INMET_ARCHIVE_URL?.trim() || 'https://portal.inmet.gov.br';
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
    if (process.env.WEATHER_WORKER === 'off') return;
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
        // Token errado vem com status 200 e este texto no lugar dos dados.
        if (raw.length < 200 && /chave\s+inv[aá]lida/i.test(raw)) throw new InmetError('INMET recusou o token (chave inválida): confira INMET_TOKEN.', 401);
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

  /** Versão do pacote do ano no portal (ETag ou data de alteração). null: o pacote do ano ainda não existe. */
  private async archiveVersion(url: string, year: number): Promise<string | null> {
    let last = new InmetError(`Portal do INMET não respondeu (pacote de ${year}).`, null);
    for (let attempt = 1; attempt <= ATTEMPTS; attempt += 1) {
      if (attempt > 1) await this.wait();
      try {
        const response = await fetch(url, { method: 'HEAD', signal: AbortSignal.timeout(TIMEOUT_MS) });
        if (response.status === 404) return null;
        if (!response.ok) {
          last = new InmetError(`Portal do INMET respondeu ${response.status} (pacote de ${year}).`, response.status);
          continue;
        }
        const version = (response.headers.get('etag') ?? response.headers.get('last-modified') ?? response.headers.get('content-length') ?? '').trim();
        if (version === '') return `sem-versao-${new Date().toISOString().slice(0, 7)}`; // sem cabeçalho: relê uma vez por mês
        return version.slice(0, 200);
      } catch (error) {
        last = new InmetError(`Portal do INMET fora do ar ou sem resposta (pacote de ${year}; ${error instanceof Error ? error.name : 'erro'}).`, null);
      }
    }
    throw last;
  }

  /** Baixa o pacote do ano para o disco (ele não cabe bem na memória). */
  private async download(url: string, file: string, year: number): Promise<void> {
    let last = new InmetError(`Portal do INMET não respondeu (pacote de ${year}).`, null);
    for (let attempt = 1; attempt <= ATTEMPTS; attempt += 1) {
      if (attempt > 1) await this.wait();
      try {
        const response = await fetch(url, { signal: AbortSignal.timeout(ARCHIVE_TIMEOUT_MS) });
        if (!response.ok || !response.body) {
          last = new InmetError(`Portal do INMET respondeu ${response.status} (pacote de ${year}).`, response.status);
          continue;
        }
        let size = 0;
        const limit = new Transform({
          transform(chunk: Buffer, _encoding, callback) {
            size += chunk.length;
            callback(size > ARCHIVE_MAX_BYTES ? new Error('grande') : null, chunk);
          },
        });
        await pipeline(Readable.fromWeb(response.body as Parameters<typeof Readable.fromWeb>[0]), limit, createWriteStream(file));
        return;
      } catch (error) {
        last = new InmetError(`Download do pacote de ${year} do INMET não terminou (${error instanceof Error ? error.name : 'erro'}).`, null);
      }
    }
    throw last;
  }

  /**
   * Pacotes anuais: para cada ano do intervalo do painel, lê as estações em uso que ainda não leram a
   * versão publicada. Devolve quantas estações foram lidas.
   */
  private async loadArchives(counts: { read: number; changed: number; failed: number }): Promise<number> {
    const now = new Date();
    const firstYear = new Date(now.getTime() - ARCHIVE_DAYS * 86_400_000).getUTCFullYear();
    let loaded = 0;
    let failure: Error | null = null;
    for (let year = firstYear; year <= now.getUTCFullYear(); year += 1) {
      let dir: string | null = null;
      try {
        const url = archiveUrl(this.archiveBaseUrl, year);
        const version = await this.archiveVersion(url, year);
        if (version === null) continue;
        const wanted = await this.query<string[]>('SELECT app.weather_archive_wanted($1, $2) AS x', [year, version]);
        if (wanted.length === 0) continue;
        dir = await mkdtemp(join(tmpdir(), 'suri-clima-'));
        const file = join(dir, `${year}.zip`);
        await this.download(url, file, year);
        const found = await readArchive(file, new Set(wanted), async (code, content) => {
          const days = parseArchiveCsv(content);
          const saved = await this.query<{ read: number; changed: number }>('SELECT app.weather_put_days($1, $2::jsonb) AS x', [code, JSON.stringify(days)]);
          counts.read += saved.read;
          counts.changed += saved.changed;
        });
        // A estação que não está no pacote também fica marcada: não adianta baixar de novo por ela.
        for (const code of wanted) await this.query('SELECT app.weather_archive_done($1, $2, $3) AS x', [year, code, version]);
        loaded += found.length;
      } catch (error) {
        failure = error as Error;
        counts.failed += 1;
        this.logger.pino.warn({ context: 'WeatherService', year, reason: failure.message }, 'pacote anual do clima não foi lido');
      } finally {
        if (dir) await rm(dir, { recursive: true, force: true }).catch(() => undefined);
      }
    }
    if (failure && loaded === 0) throw failure;
    return loaded;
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

        // 2. Histórico pelos pacotes anuais abertos (sem token).
        let done = 0;
        try {
          done += await this.loadArchives(counts);
        } catch (error) {
          failure = error as Error;
        }

        // 3. Dias recentes de cada estação em uso, pela API (só com token).
        const wanted = this.token ? await this.query<Wanted[]>('SELECT app.weather_wanted(now()) AS x', []) : [];
        const failedBefore = counts.failed;
        let asked = 0;
        for (const item of wanted) {
          if (asked > 0) await this.wait();
          asked += 1;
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
              counts.failed += wanted.length - asked;
              break;
            }
          }
        }
        // Falha quando nada veio, ou quando a API falhou em todas as estações pedidas (token recusado,
        // INMET fora do ar): estação fora do ar num dia é comum e a vizinha cobre.
        const apiFailed = wanted.length > 0 && counts.failed - failedBefore >= wanted.length;
        if (failure && (done === 0 || apiFailed)) failRoutine(failure.message);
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
