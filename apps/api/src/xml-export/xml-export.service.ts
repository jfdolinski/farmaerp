import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { mkdir, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService, type DbClient } from '../database.service.js';
import { importsDir } from '../imports/imports.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';
import { ZIP_MAX_BYTES, ZIP_MAX_ENTRIES, ZipWriter } from './zip-writer.js';

const TICK_MS = 15_000;
const EXPIRE_EVERY_MS = 60 * 60_000;
/** Documentos por página: a nota de compra pode ter até 5 MB, as outras ficam em poucos KB. */
const PAGE = 200;
const BIG_PAGE = 20;
const BIG_SOURCES = new Set(['purchase', 'dfe', 'central_nfe']);

interface Job {
  id: string;
  origin: 'manual' | 'accountant';
  date_from: string;
  date_to: string;
  sources: string[];
  part_bytes: number;
}

interface Row {
  id: string;
  path: string;
  cnpj: string;
  folder: string;
  file: string;
  access_key: string | null;
  day: string;
  model: string | null;
  series: number | null;
  number: number | null;
  total: number | null;
  status: string;
  xml: string;
}

/**
 * Pasta dos arquivos de exportação: dentro do volume da importação quando ele existe (sobrevive à
 * publicação da API); sem ele, a pasta temporária do servidor (o arquivo some numa nova publicação).
 */
export function xmlExportDir(): string {
  const configured = process.env.XML_EXPORT_DIR?.trim();
  if (configured) return configured;
  const volume = importsDir();
  return volume ? join(volume, 'xml-export') : join(tmpdir(), 'suri-xml-export');
}

export const xmlExportFile = (dir: string, id: string, part: number) => join(dir, `${id}-${part}.zip`);

/** Campo do resumo: sem ponto e vírgula nem quebra de linha. */
const cell = (value: string | number | null) => (value === null ? '' : String(value).replace(/[;\r\n"]/g, ' '));
const money = (value: number | null) => (value === null ? '' : Number(value).toFixed(2).replace('.', ','));

/** Linha do resumo.csv de um documento (o Excel em português abre com ponto e vírgula). */
export function summaryLine(row: Omit<Row, 'xml' | 'id' | 'path'>): string {
  return [
    cell(row.cnpj), cell(row.folder), cell(row.file), cell(row.model), cell(row.series), cell(row.number),
    // Aspas e apóstrofo não: a chave vai com um espaço na frente para a planilha não virar número.
    row.access_key ? ` ${row.access_key}` : '', row.day.split('-').reverse().join('/'), money(row.total), cell(row.status),
  ].join(';');
}

export const SUMMARY_HEAD = 'CNPJ da filial;Pasta;Arquivo;Modelo;Série;Número;Chave de acesso;Data;Valor;Situação';

/**
 * Exportação de XML: monta em segundo plano o ZIP pedido na retaguarda (ou pelo envio ao contador).
 * O banco decide o que entra (app.xml_export_page); aqui só se grava o arquivo, em partes quando ele
 * passa do limite. Cada parte leva um resumo.csv dos documentos dela. XML_EXPORT_WORKER=off desliga.
 */
@Injectable()
export class XmlExportService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer?: NodeJS.Timeout;
  private running = false;
  private expiredAt = 0;
  /** Trocado nos testes para forçar a divisão em partes. */
  partBytesLimit = ZIP_MAX_BYTES;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.XML_EXPORT_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('xml_export', () => this.tick()), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  private worker<T>(fn: (client: DbClient) => Promise<T>): Promise<T> {
    return this.database.withContext(fn, { worker: 'xml_export' });
  }

  private query<T>(sql: string, params: unknown[] = []): Promise<T> {
    return this.worker(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x);
  }

  /** Uma exportação por rodada. Nunca lança. */
  async tick(): Promise<void> {
    if (this.running) return;
    this.running = true;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const job = await this.query<Job | null>('SELECT app.xml_export_claim() AS x');
        if (job) await this.process(job);
        if (Date.now() - this.expiredAt > EXPIRE_EVERY_MS) {
          this.expiredAt = Date.now();
          await this.expire();
        }
      });
    } catch (error) {
      this.logger.pino.error({ context: 'XmlExportService', err: error }, 'falha na exportação de XML');
      failRoutine(error);
    } finally {
      this.running = false;
    }
  }

  /** Apaga do disco os arquivos das exportações vencidas. */
  private async expire(): Promise<void> {
    const ids = await this.query<string[]>('SELECT app.xml_export_expire() AS x');
    if (ids.length === 0) return;
    const dir = xmlExportDir();
    const names = await readdir(dir).catch(() => [] as string[]);
    for (const name of names) {
      if (ids.some((id) => name.startsWith(`${id}-`))) await rm(join(dir, name), { force: true });
    }
  }

  private async removeParts(dir: string, id: string): Promise<void> {
    const names = await readdir(dir).catch(() => [] as string[]);
    for (const name of names) if (name.startsWith(`${id}-`)) await rm(join(dir, name), { force: true });
  }

  private async process(job: Job): Promise<void> {
    const dir = xmlExportDir();
    const limit = Math.min(job.part_bytes, this.partBytesLimit, ZIP_MAX_BYTES);
    let zip: ZipWriter | null = null;
    try {
      try {
        await mkdir(dir, { recursive: true });
        // Sobras de uma tentativa interrompida.
        await this.removeParts(dir, job.id);
      } catch {
        throw Object.assign(new Error('pasta da exportação indisponível'), { exportCode: 'FA423' });
      }
      let parts = 0;
      let bytes = 0;
      let documents = 0;
      let summary: string[] = [];
      const seen = new Set<string>();
      const closePart = async () => {
        if (!zip) return;
        // Com BOM: o Excel reconhece os acentos.
        await zip.add('resumo.csv', Buffer.from(`\uFEFF${[SUMMARY_HEAD, ...summary].join('\r\n')}\r\n`, 'utf8'));
        bytes += await zip.close();
        zip = null;
        summary = [];
      };
      for (const source of job.sources) {
        const size = BIG_SOURCES.has(source) ? BIG_PAGE : PAGE;
        let after: string | null = null;
        for (;;) {
          const rows: Row[] = await this.query<Row[]>('SELECT app.xml_export_page($1, $2, $3, $4) AS x', [job.id, source, after, size]);
          for (const row of rows) {
            // O mesmo documento por dois caminhos (ou dois eventos iguais) não se sobrepõe no arquivo.
            let path = row.path;
            for (let n = 2; seen.has(path); n += 1) path = row.path.replace(/\.xml$/, `-${n}.xml`);
            seen.add(path);
            const content = Buffer.from(row.xml, 'utf8');
            const line = summaryLine({ ...row, file: path.slice(path.lastIndexOf('/') + 1) });
            // O resumo entra no fim da parte: o espaço dele é reservado desde já.
            const reserve = ZipWriter.cost('resumo.csv', (summary.length + 2) * 200 + line.length);
            if (zip && (zip.count + 2 > ZIP_MAX_ENTRIES || zip.bytes + ZipWriter.cost(path, content.length) + reserve > limit)) await closePart();
            if (!zip) {
              parts += 1;
              zip = await ZipWriter.create(xmlExportFile(dir, job.id, parts));
            }
            await zip.add(path, content);
            summary.push(line);
            documents += 1;
          }
          if (rows.length < size) break;
          after = rows[rows.length - 1].id;
        }
      }
      // Sem documento nenhum, a exportação termina sem arquivo: a tela diz que não havia o que exportar.
      await closePart();
      await this.query('SELECT app.xml_export_finish($1, $2, $3, $4) AS x', [job.id, documents, bytes, parts]);
      countRoutine({ read: documents, changed: 1 });
      this.logger.pino.info({ context: 'XmlExportService', exportId: job.id, documents, parts, bytes }, 'exportação de XML pronta');
    } catch (error) {
      if (zip) await (zip as ZipWriter).abort();
      await this.removeParts(dir, job.id).catch(() => undefined);
      const code = (error as { exportCode?: string }).exportCode ?? ((error as NodeJS.ErrnoException).code === 'ENOSPC' ? 'FA423' : 'FA422');
      await this.query('SELECT app.xml_export_fail($1, $2) AS x', [job.id, code]).catch(() => undefined);
      countRoutine({ failed: 1 });
      this.logger.pino.error({ context: 'XmlExportService', exportId: job.id, err: error }, 'exportação de XML falhou');
    }
  }
}
