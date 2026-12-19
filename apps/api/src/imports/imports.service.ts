import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { existsSync } from 'node:fs';
import { readFile, rm } from 'node:fs/promises';
import { join } from 'node:path';
import yauzl from 'yauzl';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService, type DbClient } from '../database.service.js';
import { getError } from '@farmaerp/error-catalog';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { detectArchive, extractArchive, extractedEntries } from './archive.js';
import { parseEntry } from './nfe-parse.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';

const TICK_MS = 10_000;
/** Uma nota tem poucos KB; acima disso a entrada não é lida (protege a memória). */
const MAX_ENTRY_BYTES = 10 * 1024 * 1024;
const PROGRESS_EVERY = 100;
/** Notas liberadas pela plataforma: reservadas de 50 em 50, por até 8 segundos a cada rodada. */
const RELEASED_BATCH = 50;
const RELEASED_BUDGET_MS = 8_000;

interface ReleasedNote {
  import_id: string;
  entry: string;
  model: '55' | '65';
  note: unknown;
}

/** Volume padrão no servidor (EasyPanel): basta montar o volume, sem variável. */
export const DEFAULT_IMPORTS_DIR = '/data/imports';

/**
 * Pasta dos arquivos enviados: IMPORTS_DIR, ou o volume padrão quando ele existe. Sem nenhum dos
 * dois, a importação fica indisponível.
 */
export function importsDir(defaultDir = DEFAULT_IMPORTS_DIR): string | null {
  const dir = process.env.IMPORTS_DIR;
  if (dir && dir.trim() !== '') return dir;
  return existsSync(defaultDir) ? defaultDir : null;
}

export const importFilePath = (dir: string, id: string) => join(dir, `${id}.zip`);

export interface ImportTotals {
  entries: number;
  models: Record<string, number>;
  imported: number;
  duplicate: number;
  ignored: number;
  failed: number;
  canceled: number;
  /** Notas de CNPJ que o cliente ainda não tem: esperam o administrador da plataforma. */
  waiting: number;
}

/** Texto da entrada: UTF-8, ou ISO-8859-1 quando o XML declara. */
function decode(buffer: Buffer): string {
  const head = buffer.subarray(0, 200).toString('latin1');
  return /encoding=["']iso-8859-1["']/i.test(head) ? buffer.toString('latin1') : buffer.toString('utf8').replace(/^﻿/, '');
}

/** Lê as entradas do .zip uma a uma (sem carregar o arquivo inteiro na memória). */
function readEntries(path: string, onEntry: (name: string, content: Buffer | null) => Promise<void>): Promise<void> {
  return new Promise((resolve, reject) => {
    yauzl.open(path, { lazyEntries: true, autoClose: true }, (openError, zip) => {
      if (openError || !zip) {
        reject(openError ?? new Error('zip'));
        return;
      }
      zip.on('error', reject);
      zip.on('end', () => resolve());
      zip.on('entry', (entry: yauzl.Entry) => {
        const name = entry.fileName;
        if (name.endsWith('/')) {
          zip.readEntry();
          return;
        }
        if (!/\.xml$/i.test(name) || entry.uncompressedSize > MAX_ENTRY_BYTES) {
          onEntry(name, null).then(() => zip.readEntry(), reject);
          return;
        }
        zip.openReadStream(entry, (streamError, stream) => {
          if (streamError || !stream) {
            onEntry(name, null).then(() => zip.readEntry(), reject);
            return;
          }
          const chunks: Buffer[] = [];
          stream.on('data', (chunk: Buffer) => chunks.push(chunk));
          stream.on('error', reject);
          stream.on('end', () => {
            onEntry(name, Buffer.concat(chunks)).then(() => zip.readEntry(), reject);
          });
        });
      });
      zip.readEntry();
    });
  });
}

/** Lê só as entradas pedidas, na ordem da lista (o .zip permite ir direto a cada uma). */
export function readEntriesInOrder(path: string, names: string[], onEntry: (name: string, content: Buffer) => Promise<void>): Promise<void> {
  return new Promise((resolve, reject) => {
    yauzl.open(path, { lazyEntries: true, autoClose: false }, (openError, zip) => {
      if (openError || !zip) {
        reject(openError ?? new Error('zip'));
        return;
      }
      const wanted = new Set(names);
      const found = new Map<string, yauzl.Entry>();
      const read = (entry: yauzl.Entry) =>
        new Promise<Buffer>((done, fail) => {
          zip.openReadStream(entry, (streamError, stream) => {
            if (streamError || !stream) {
              fail(streamError ?? new Error('zip'));
              return;
            }
            const chunks: Buffer[] = [];
            stream.on('data', (chunk: Buffer) => chunks.push(chunk));
            stream.on('error', fail);
            stream.on('end', () => done(Buffer.concat(chunks)));
          });
        });
      zip.on('error', (error) => {
        zip.close();
        reject(error);
      });
      zip.on('entry', (entry: yauzl.Entry) => {
        if (wanted.has(entry.fileName) && !found.has(entry.fileName)) found.set(entry.fileName, entry);
        zip.readEntry();
      });
      zip.on('end', () => {
        void (async () => {
          for (const name of names) {
            const entry = found.get(name);
            if (entry) await onEntry(name, await read(entry));
          }
        })().then(
          () => {
            zip.close();
            resolve();
          },
          (error: unknown) => {
            zip.close();
            reject(error);
          },
        );
      });
      zip.readEntry();
    });
  });
}

/** Entradas do arquivo enviado, qualquer que seja o formato. */
interface EntrySource {
  /** Todas, na ordem do arquivo (conteúdo null: não é XML ou é grande demais). */
  each(onEntry: (name: string, content: Buffer | null) => Promise<void>): Promise<void>;
  /** Só as pedidas, na ordem da lista. */
  inOrder(names: string[], onEntry: (name: string, content: Buffer) => Promise<void>): Promise<void>;
  /** Apaga o que foi extraído (o arquivo enviado é apagado à parte). */
  dispose(): Promise<void>;
}

/** Parece XML: o nome termina em .xml ou o conteúdo começa com "<" (XML solto dentro de .gz ou .bz2). */
const looksLikeXml = (name: string, content: Buffer) =>
  /\.xml$/i.test(name) || /^\s*</.test(content.subarray(0, 64).toString('latin1').replace(/^\uFEFF|^\xEF\xBB\xBF/, ''));

/**
 * Abre o arquivo enviado: .zip é lido direto; .7z, .rar, .tar, .gz, .bz2 (e .tar.gz, .tar.bz2) são
 * extraídos numa pasta ao lado, apagada no fim. O formato vem do conteúdo, não do nome.
 */
export async function openEntrySource(path: string): Promise<EntrySource> {
  const kind = await detectArchive(path);
  if (kind === 'zip') {
    return {
      each: (onEntry) => readEntries(path, onEntry),
      inOrder: (names, onEntry) => readEntriesInOrder(path, names, onEntry),
      dispose: async () => undefined,
    };
  }
  if (kind === 'unknown') throw new Error('formato de arquivo não reconhecido');
  const outDir = `${path}.d`;
  try {
    await extractArchive(path, kind, outDir);
  } catch (error) {
    await rm(outDir, { recursive: true, force: true });
    throw error;
  }
  const entries = await extractedEntries(outDir);
  const byName = new Map(entries.map((entry) => [entry.name, entry]));
  const contentOf = async (entry: { name: string; file: string; size: number }) => {
    if (entry.size > MAX_ENTRY_BYTES) return null;
    const content = await readFile(entry.file);
    return looksLikeXml(entry.name, content) ? content : null;
  };
  return {
    each: async (onEntry) => {
      for (const entry of entries) await onEntry(entry.name, await contentOf(entry));
    },
    inOrder: async (names, onEntry) => {
      for (const name of names) {
        const entry = byName.get(name);
        const content = entry ? await contentOf(entry) : null;
        if (content) await onEntry(name, content);
      }
    },
    dispose: () => rm(outDir, { recursive: true, force: true }),
  };
}

/** Falha do banco no meio da importação: o arquivo não tem culpa. */
class ImportDatabaseError extends Error {
  constructor(readonly original: unknown) {
    super('falha do banco na importação');
  }

  /** O banco recusou esta chamada (dado ou regra). Queda, espera estourada ou trava não contam. */
  get refused(): boolean {
    const code = (this.original as { code?: unknown } | null)?.code;
    // 08 conexão, 25 transação, 40 trava, 53 recursos, 55 objeto em uso, 57 banco parando, 58 e XX internos.
    return typeof code === 'string' && /^[0-9A-Z]{5}$/.test(code) && !/^(08|25|40|53|55|57|58|XX|EA|EC|EH|EN|EP|ET)/.test(code) && code !== 'FA006';
  }
}

/** Motivo que aparece na tela quando o arquivo não pôde ser lido. */
const fileFailure = (error: unknown) =>
  /^E[A-Z]+$/.test(String((error as { code?: unknown } | null)?.code ?? ''))
    ? 'O servidor não conseguiu ler o arquivo. Envie de novo.'
    : 'Arquivo compactado inválido ou corrompido.';

/** Data de emissão para ordenar (sem data válida, vai para o fim). */
const emittedTime = (value: string) => {
  const time = Date.parse(value);
  return Number.isNaN(time) ? Number.MAX_SAFE_INTEGER : time;
};

/**
 * Processa os arquivos da fila: cada XML vira uma chamada ao banco (uma transação por nota). A
 * primeira leitura do arquivo separa tudo e anota a data de cada NFC-e; depois as NFC-e entram da
 * mais antiga para a mais recente (o preço do produto fica o da nota mais recente, regra no banco),
 * e só então as NF-e (modelo 55), que dependem das filiais para saber a direção da nota. Os
 * cancelamentos ficam para o fim. Reprocessar é seguro: nota repetida é ignorada pela chave.
 */
@Injectable()
export class ImportsService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.IMPORTS_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('imports', () => this.tick()), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  private worker<T>(fn: (client: DbClient) => Promise<T>): Promise<T> {
    return this.database.withContext(fn, { worker: 'import' });
  }

  /** Um arquivo por rodada. Nunca lança. */
  async tick(): Promise<void> {
    const dir = importsDir();
    if (this.running || !dir) return;
    this.running = true;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const job = await this.worker(async (client) =>
          (await client.query<{ j: { id: string } | null }>('SELECT app.claim_document_import() AS j')).rows[0].j,
        );
        if (job) {
          const totals = await this.process(dir, job.id);
          countRoutine({ read: totals.entries, changed: Math.max(totals.imported + totals.canceled, 1), failed: totals.failed });
        }
        const released = await this.processReleased();
        if (released > 0) countRoutine({ read: released, changed: released });
      });
    } catch (error) {
      this.logger.pino.error({ context: 'ImportsService', err: error }, 'falha no processamento da importação');
      failRoutine(error);
    } finally {
      this.running = false;
    }
  }

  /**
   * Notas que esperavam o destino do CNPJ e foram liberadas pela plataforma: entram pela
   * importação delas (NFC-e antes, que criam os produtos). Uma falha não para as outras.
   */
  async processReleased(budgetMs = RELEASED_BUDGET_MS): Promise<number> {
    const started = Date.now();
    let total = 0;
    while (Date.now() - started < budgetMs) {
      const notes = await this.worker(async (client) =>
        (await client.query<{ n: ReleasedNote[] }>('SELECT app.claim_released_import_notes($1) AS n', [RELEASED_BATCH])).rows[0].n,
      );
      if (notes.length === 0) break;
      for (const note of notes) {
        const function_ = note.model === '55' ? 'import_nfe' : 'import_nfce';
        try {
          await this.worker((client) =>
            client.query(`SELECT app.${function_}($1, $2, $3::jsonb)`, [note.import_id, note.entry, JSON.stringify(note.note)]),
          );
        } catch (error) {
          this.logger.pino.warn({ context: 'ImportsService', importId: note.import_id, model: note.model, err: error }, 'nota liberada não processada');
        }
      }
      total += notes.length;
    }
    if (total > 0) this.logger.pino.info({ context: 'ImportsService', released: total }, 'notas liberadas pela plataforma');
    return total;
  }

  async process(dir: string, id: string): Promise<ImportTotals> {
    const totals: ImportTotals = { entries: 0, models: {}, imported: 0, duplicate: 0, ignored: 0, failed: 0, canceled: 0, waiting: 0 };
    const cancels: { entry: string; key: string; at: string | null }[] = [];
    const worker = <T>(fn: (client: DbClient) => Promise<T>): Promise<T> =>
      this.worker(fn).catch((error: unknown) => {
        throw new ImportDatabaseError(error);
      });
    const record = (entry: string, key: string | null, model: string | null, result: string, reason: string) =>
      worker((client) =>
        client.query('SELECT app.import_note_result($1, $2, $3, $4, $5, NULL, $6)', [id, entry, key, model, result, reason]),
      );
    // Uma nota recusada pelo banco fica no relatório como falha e não para as outras.
    const orFail = async (entry: string, key: string, model: string, work: () => Promise<void>) => {
      try {
        await work();
      } catch (error) {
        if (!(error instanceof ImportDatabaseError) || !error.refused) throw error;
        this.logger.pino.warn({ context: 'ImportsService', importId: id, model, err: error.original }, 'nota recusada pelo banco');
        await worker((client) =>
          client.query('SELECT app.import_note_result($1, $2, $3, $4, $5, $6, $7)', [
            id, entry, key, model, 'failed', 'FA743', getError('FA743').message,
          ]),
        );
        totals.failed += 1;
      }
    };
    const store = (name: string, function_: string, note: { access_key: string; model: string }) => orFail(name, note.access_key, note.model, async () => {
      const { rows } = await worker((client) =>
        client.query<{ r: { result: keyof ImportTotals } }>(`SELECT app.${function_}($1, $2, $3::jsonb) AS r`, [
          id, name, JSON.stringify(note),
        ]),
      );
      const result = rows[0].r.result;
      if (result === 'imported' || result === 'duplicate' || result === 'ignored' || result === 'failed' || result === 'waiting') {
        totals[result] += 1;
      }
    });
    let pendingNfe = 0;
    const nfce: { name: string; time: number }[] = [];
    const progress = (status: string | null, error: string | null) =>
      worker((client) =>
        client.query('SELECT app.document_import_progress($1, $2::jsonb, $3, $4)', [id, JSON.stringify(totals), status, error]),
      );
    let source: EntrySource | null = null;
    try {
      source = await openEntrySource(importFilePath(dir, id));
      await source.each(async (name, content) => {
        totals.entries += 1;
        if (content === null) {
          totals.ignored += 1;
          await record(name, null, null, 'ignored', 'Entrada que não é XML de nota.');
        } else {
          const parsed = parseEntry(decode(content));
          if (parsed.kind === 'note') {
            const model = parsed.note.model;
            totals.models[model] = (totals.models[model] ?? 0) + 1;
            // As NFC-e entram depois, em ordem de data; as NF-e, por último.
            if (model === '55') pendingNfe += 1;
            else nfce.push({ name, time: emittedTime(parsed.note.emitted_at) });
          } else if (parsed.kind === 'cancel') {
            cancels.push({ entry: name, key: parsed.accessKey, at: parsed.canceledAt });
          } else if (parsed.kind === 'other') {
            const model = parsed.model ?? 'evento';
            totals.models[model] = (totals.models[model] ?? 0) + 1;
            totals.ignored += 1;
            await record(name, parsed.accessKey, parsed.model, 'ignored', parsed.reason);
          } else {
            totals.failed += 1;
            await record(name, null, null, 'failed', parsed.reason);
          }
        }
        if (totals.entries % PROGRESS_EVERY === 0) await progress(null, null);
      });
      // NFC-e da mais antiga para a mais recente (empate: a ordem do arquivo).
      nfce.sort((x, y) => x.time - y.time);
      let doneNfce = 0;
      await source.inOrder(nfce.map((entry) => entry.name), async (name, content) => {
        const parsed = parseEntry(decode(content));
        if (parsed.kind !== 'note' || parsed.note.model === '55') return;
        await store(name, 'import_nfce', parsed.note);
        doneNfce += 1;
        if (doneNfce % PROGRESS_EVERY === 0) await progress(null, null);
      });
      // Depois, só as NF-e.
      if (pendingNfe > 0) {
        let done = 0;
        await source.each(async (name, content) => {
          if (content === null) return;
          const parsed = parseEntry(decode(content));
          if (parsed.kind !== 'note' || parsed.note.model !== '55') return;
          await store(name, 'import_nfe', parsed.note);
          done += 1;
          if (done % PROGRESS_EVERY === 0) await progress(null, null);
        });
      }
      for (const cancel of cancels) {
        await orFail(cancel.entry, cancel.key, cancel.key.slice(20, 22), async () => {
          await worker((client) =>
            client.query('SELECT app.import_nfce_cancel($1, $2, $3, $4)', [id, cancel.entry, cancel.key, cancel.at]),
          );
          totals.canceled += 1;
        });
      }
      await progress('done', null);
      await rm(importFilePath(dir, id), { force: true });
      this.logger.pino.info({ context: 'ImportsService', importId: id, totals }, 'importação concluída');
    } catch (error) {
      if (error instanceof ImportDatabaseError) {
        // O arquivo fica guardado: quando a reserva vencer (30 minutos), a fila continua de onde parou.
        this.logger.pino.error({ context: 'ImportsService', importId: id, err: error.original }, 'importação parada por falha do banco; continua depois');
        return totals;
      }
      await progress('failed', fileFailure(error));
      this.logger.pino.warn({ context: 'ImportsService', importId: id, err: error }, 'importação com arquivo inválido');
    } finally {
      await source?.dispose().catch(() => undefined);
    }
    return totals;
  }
}
