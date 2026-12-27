import { codeFromDbError, FALLBACK_CODE } from '@farmaerp/error-catalog';
import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { DatabaseService } from '../database.service.js';
import { open, seal } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { CATALOG_KEY, CatalogClient, CatalogUnavailable, catalogUrl, CompetitorAnswer, Fetcher, MappedItem, mapItem } from './catalog-client.js';
import { competitorProduct, CompetitorProduct } from './competitor-prices.js';
import { PreparedImage, prepareImage } from './catalog-images.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';

const WORKER = { worker: 'catalog' };
const BATCH = 500;
/** A rotina das imagens busca em lotes até acabar a fila, por no máximo este tempo. */
const IMAGES_BUDGET_MS = 30 * 60_000;
/** Tabelas fiscais (NCM e NBS): a parte que vai ao banco de cada vez. */
const TABLE_BATCH = 200;
const REQUESTS_EVERY_MS = 60_000;
/** Acima disso, uma chamada à lista inteira sai mais barata que uma por produto. */
const REQUESTS_ONE_BY_ONE = 30;

type SyncResult = 'busy' | 'unchanged' | 'updated' | 'failed' | 'no_key';
type FiscalTable = 'ncm' | 'nbs';

/** Resultado de refazer os vínculos de um cliente (app.catalog_relink). */
export interface RelinkGroupResult {
  groupId: string;
  name: string;
  unlinked: number;
  relinked: number;
  withoutCatalog: number;
  hasKey: boolean;
}

/** Andamento de "Refazer vínculos": o que roda agora ou o último que terminou desde que a API subiu. */
export interface RelinkProgress {
  running: boolean;
  startedAt: string;
  finishedAt: string | null;
  total: number;
  /** Clientes que não deram certo, com o código do erro (nada mudou neles). */
  failed: string[];
  results: RelinkGroupResult[];
}
export type FiscalTableResult = 'busy' | 'updated' | 'failed' | 'no_key';

interface RefreshRequest {
  request_id: string;
  source_key: string;
  external_hash: string | null;
  branch_id: string;
  encrypted_key: Buffer;
}

/** O que o banco manda procurar nos preços da concorrência: a chave, a cidade da filial e os itens. */
interface CompetitorLookup {
  key_branch_id: string;
  encrypted_key: Buffer;
  city: string | null;
  state: string | null;
  items: { product_id: string; external_id: string | null; barcodes: string[] }[];
}

export interface CompetitorResult {
  city: string | null;
  state: string | null;
  items: CompetitorProduct[];
}

/** A chave de uma filial só abre com o contexto dela: copiada para outra filial no banco, não abre. */
const keyContext = (branchId: string) => `catalog:${branchId}`;

/**
 * Ligação direta com o Catálogo externo. Cada filial é uma empresa no Catálogo, com a própria chave.
 * * A busca do cadastro vai direto à API do Catálogo (com a chave da filial principal do usuário);
 *   os itens achados ficam guardados para poder vincular (a limpeza diária tira os não vinculados).
 * * Uma vez ao dia, uma chamada à lista do Catálogo (com ETag) atualiza os vinculados a produto com
 *   estoque (e os serviços); a manual atualiza todos os guardados. O resto da lista é descartado.
 * * Produto de nota importada ou que voltou a ter estoque entra numa fila (o banco decide) e é
 *   atualizado em até um minuto.
 * * As imagens dos itens vinculados vêm uma vez ao dia, de madrugada, depois da lista (e na hora em
 *   que alguém vincula um produto).
 * Sem CATALOG_URL, fica desligada; CATALOG_WORKER=off desliga só a rotina.
 */
/** O código de barras como o cadastro guarda (13 dígitos): igual a app.normalize_barcode do banco. */
const normalizeBarcode = (code: string): string => {
  const value = code.trim();
  if (!/^\d+$/.test(value)) return value;
  return value.length > 13 ? value.slice(-13) : value.padStart(13, '0');
};

@Injectable()
export class CatalogSyncService implements OnApplicationBootstrap, OnModuleDestroy {
  private timers: NodeJS.Timeout[] = [];
  private url: string | null = catalogUrl();
  private fetcher: Fetcher = fetch;
  private imagesRunning = false;

  /**
   * Chave salva começa a cópia na hora (e as imagens e a tributação depois), sem esperar a
   * madrugada. Desligada com CATALOG_WORKER=off, como a rotina; os testes ligam quando precisam.
   */
  startAfterKey = process.env.CATALOG_WORKER !== 'off';

  /** Última rodada começada por uma chave salva (para os testes esperarem). */
  afterKey: Promise<void> = Promise.resolve();
  private tablesRunning = false;
  private requestsRunning = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  /** Para os testes: outro endereço (ou nenhum) e outro cliente HTTP. */
  useCatalog(url: string | null, fetcher: Fetcher = fetch): void {
    this.url = url;
    this.fetcher = fetcher;
  }

  get configured(): boolean {
    return this.url !== null;
  }

  private client(key: string): CatalogClient {
    if (!this.url) throw new AppError('FA228');
    return new CatalogClient({ url: this.url, key }, this.fetcher);
  }

  onApplicationBootstrap(): void {
    if (process.env.CATALOG_WORKER === 'off' || !this.url) return;
    const later = (fn: () => Promise<unknown>, ms: number, repeat: boolean) => {
      const timer = repeat ? setInterval(() => void fn(), ms) : setTimeout(() => void fn(), ms);
      timer.unref();
      this.timers.push(timer);
    };
    later(
      () =>
        this.routines
          .track('catalog_requests', () => this.syncRequests(), (n) => ({ changed: n }))
          .catch((error) => this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Fila do Catálogo falhou')),
      REQUESTS_EVERY_MS,
      true,
    );
    // Uma vez ao dia, de madrugada (o banco marca a hora; a API que subiu depois roda ao subir): a lista
    // de produtos, depois as imagens e as tabelas fiscais.
    this.routines.register('catalog_products', async () => {
      const result = await this.sync('schedule');
      if (result === 'failed') failRoutine('A lista do Catálogo não veio. O motivo está em Plataforma › Catálogo.');
    });
    this.routines.register('catalog_images', () => this.syncAllImages());
    this.routines.register('catalog_fiscal_tables', async () => {
      const result = await this.syncFiscalTables('schedule');
      if (result.ncm === 'failed' || result.nbs === 'failed') failRoutine('Tabela de NCM ou de NBS não veio. O motivo está em Fiscal › Tabelas.');
    });
  }

  /** Imagens de todos os itens vinculados que estão na fila, em lotes. */
  async syncAllImages(budgetMs = IMAGES_BUDGET_MS): Promise<void> {
    const deadline = Date.now() + budgetMs;
    // Lote sem nenhuma imagem em dia: o que sobrou na fila falhou e fica para amanhã.
    while ((await this.syncImages()) > 0 && Date.now() < deadline);
  }

  onModuleDestroy(): void {
    for (const timer of this.timers) clearTimeout(timer);
  }

  // ===== Chave da filial =====

  /**
   * Confere a chave no Catálogo e guarda cifrada. A permissão é conferida antes de tudo: quem não
   * pode trocar a chave da filial não chega a falar com o Catálogo.
   */
  async setBranchKey(branchId: string, key: string): Promise<{ keyPrefix: string }> {
    if (!CATALOG_KEY.test(key)) throw new AppError('FA231');
    await this.database.withContext((db) => db.query("SELECT app.require_branch_permission('fiscal.certificate', $1)", [branchId]));
    let verdict: Awaited<ReturnType<CatalogClient['verify']>>;
    try {
      verdict = await this.client(key).verify();
    } catch (error) {
      if (error instanceof AppError) throw error;
      throw new AppError('FA230', { cause: error });
    }
    if (verdict !== 'ok') throw new AppError('FA229');
    const keyPrefix = key.slice(0, 8);
    await this.database.withContext((db) =>
      db.query('SELECT app.set_branch_catalog_key($1, $2, $3)', [branchId, seal(Buffer.from(key, 'utf8'), keyContext(branchId)), keyPrefix]),
    );
    if (this.startAfterKey) this.afterKey = this.refreshAll();
    return { keyPrefix };
  }

  /** Cópia, imagens e tabelas fiscais, uma depois da outra, em segundo plano (falha fica na situação da cópia). */
  private async refreshAll(): Promise<void> {
    try {
      await this.sync('manual');
      await this.syncImages();
      await this.syncFiscalTables('schedule');
    } catch (error) {
      this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Atualização do Catálogo depois da chave falhou');
    }
  }

  // ===== Cópia =====

  private async apply(items: MappedItem[]): Promise<{ changed: number; failures: { sourceKey: string; reason: string }[] }> {
    let changed = 0;
    const failures: { sourceKey: string; reason: string }[] = [];
    for (let i = 0; i < items.length; i += BATCH) {
      const part = items.slice(i, i + BATCH);
      const result = await this.database.withContext(async (db) => {
        const { rows } = await db.query<{ r: { changed: number; failures: { sourceKey: string; reason: string }[] } }>(
          'SELECT app.catalog_sync_apply($1::jsonb) AS r',
          [JSON.stringify(part)],
        );
        return rows[0].r;
      }, WORKER);
      changed += result.changed;
      failures.push(...result.failures);
    }
    return { changed, failures };
  }

  /**
   * Atualização do dia e a manual: vinculam também os produtos sem Catálogo de todos os clientes, pelo
   * código de barras principal (app.catalog_auto_link).
   *
   * Uma chamada só, com a chave de uma filial (a lista é a mesma para todas). Se
   * a chave falhar, tenta a da filial seguinte.
   */
  async sync(trigger: 'schedule' | 'manual'): Promise<SyncResult> {
    if (!this.url) return 'failed';
    const keys = await this.database.withContext(
      async (db) => (await db.query<{ branch_id: string; encrypted_key: Buffer }>('SELECT * FROM app.catalog_branch_keys()')).rows,
      WORKER,
    );
    if (keys.length === 0) return 'no_key';
    let result: SyncResult = 'failed';
    for (const key of keys) {
      result = await this.syncBranch(trigger, key.branch_id, key.encrypted_key);
      if (result !== 'failed') return result;
    }
    return result;
  }

  private async syncBranch(trigger: 'schedule' | 'manual', branchId: string, encrypted: Buffer): Promise<SyncResult> {
    const start = await this.database.withContext(async (db) => {
      const { rows } = await db.query<{ s: { runId: string; etag: string | null; hashes: Record<string, string> } | null }>(
        'SELECT app.catalog_sync_start($1, $2) AS s',
        [trigger, branchId],
      );
      return rows[0].s;
    }, WORKER);
    if (!start) return 'busy';
    const finish = (result: Record<string, unknown>, seen: string[] | null) =>
      this.database.withContext(
        (db) => db.query('SELECT app.catalog_sync_finish($1, $2::jsonb, $3)', [start.runId, JSON.stringify(result), seen]),
        WORKER,
      );
    try {
      let key: string;
      try {
        key = open(encrypted, keyContext(branchId)).toString('utf8');
      } catch {
        throw new CatalogUnavailable('A chave desta filial não abre. Cadastre a chave de novo em Fiscal, na aba Catálogo.');
      }
      const client = this.client(key);
      // Produtos sem Catálogo esperando o vínculo automático (código de barras principal). Com algum
      // que ainda não foi procurado em nenhuma lista, ela vem inteira mesmo sem mudança lá.
      const pending = await this.database.withContext(
        async (db) => (await db.query<{ code: string; fresh: boolean }>('SELECT code, fresh FROM app.catalog_link_codes()')).rows,
        WORKER,
      );
      const linkCodes = new Set(pending.map((row) => row.code));
      const autoLink = () =>
        this.database.withContext(
          async (db) => (await db.query<{ n: number }>('SELECT app.catalog_auto_link($1) AS n', [start.runId])).rows[0].n,
          WORKER,
        );
      const response = await client.catalog(pending.some((row) => row.fresh) ? null : start.etag);
      if (response.unchanged) {
        // Lista igual: o que já está guardado aqui ainda pode servir a um produto.
        await autoLink();
        await finish({ status: 'unchanged', etag: start.etag, items: 0, changed: 0, failed: 0 }, null);
        return 'unchanged';
      }
      const mapped = response.items
        .filter((item) => item.active !== false)
        .map((item) => mapItem(item, client.baseUrl))
        .filter((item): item is MappedItem => item !== null);
      // Só os itens guardados aqui (vinculados ou achados na busca); o resto da lista é descartado.
      // E os itens que algum produto sem Catálogo espera: o código de barras principal dele em um item
      // só, que não esteja pendente. O banco decide o vínculo depois de o item estar guardado.
      const wanted = new Map<string, Set<string>>();
      if (linkCodes.size > 0) {
        for (const item of mapped) {
          for (const code of item.barcodes.map(normalizeBarcode)) {
            if (linkCodes.has(code)) wanted.set(code, (wanted.get(code) ?? new Set()).add(item.sourceKey));
          }
        }
      }
      const toLink = new Set([...wanted.values()].filter((keys) => keys.size === 1).flatMap((keys) => [...keys]));
      const changedItems = mapped.filter((item) =>
        item.sourceKey in start.hashes ? start.hashes[item.sourceKey] !== item.hash : toLink.has(item.sourceKey) && !item.pending,
      );
      const { changed, failures } = await this.apply(changedItems);
      const linked = await autoLink();
      const message = failures.length
        ? `${failures.length} item(ns) recusado(s). ${failures.slice(0, 3).map((f) => `${f.sourceKey}: ${f.reason}`).join('; ')}`
        : null;
      // Item recusado não conta como visto: o que já estava aqui continua como estava.
      const refused = new Set(failures.map((f) => f.sourceKey));
      const seen = mapped.map((item) => item.sourceKey).filter((key) => !refused.has(key) || start.hashes[key] !== undefined);
      await finish({ status: 'updated', etag: response.etag, items: changedItems.length, changed, failed: failures.length, message }, seen);
      this.logger.pino.info({ context: 'CatalogSyncService', branchId, items: mapped.length, changed, failed: failures.length, linked }, 'Cópia do Catálogo concluída');
      countRoutine({ read: mapped.length, changed: changed + linked, failed: failures.length });
      return 'updated';
    } catch (error) {
      const message = error instanceof CatalogUnavailable ? error.message : 'Erro ao gravar a cópia do Catálogo.';
      this.logger.pino.warn({ context: 'CatalogSyncService', branchId, err: error }, 'Cópia do Catálogo falhou');
      await finish({ status: 'failed', message }, null).catch(() => undefined);
      return 'failed';
    }
  }

  /**
   * Fila de produtos a atualizar (nota importada, volta ao estoque). Poucos: um por um, com a chave do
   * grupo de cada um. Muitos (fim de uma importação): uma chamada à lista, com a primeira chave que
   * responder. Depois vem a tributação. Devolve quantos pedidos foram atualizados.
   */
  async syncRequests(): Promise<number> {
    if (!this.url || this.requestsRunning) return 0;
    this.requestsRunning = true;
    let done = 0;
    try {
      const claimed = await this.database.withContext(
        async (db) =>
          (await db.query<RefreshRequest>('SELECT * FROM app.catalog_refresh_claim($1)', [1000])).rows,
        WORKER,
      );
      if (claimed.length === 0) return 0;
      const finish = (rows: RefreshRequest[], result: 'ok' | 'not_found' | 'failed') =>
        rows.length === 0
          ? Promise.resolve()
          : this.database
              .withContext((db) => db.query('SELECT app.catalog_refresh_finish($1, $2)', [rows.map((row) => row.request_id), result]), WORKER)
              .then(() => undefined);
      const clientOf = (row: RefreshRequest) => this.client(open(row.encrypted_key, keyContext(row.branch_id)).toString('utf8'));
      const bySource = new Map<string, RefreshRequest[]>();
      for (const row of claimed) bySource.set(row.source_key, [...(bySource.get(row.source_key) ?? []), row]);
      const store = async (sourceKey: string, item: MappedItem | null) => {
        const rows = bySource.get(sourceKey) ?? [];
        if (!item) return finish(rows, 'not_found');
        if (item.hash !== rows[0].external_hash && (await this.apply([item])).failures.length) return finish(rows, 'failed');
        await finish(rows, 'ok');
        done += rows.length;
      };
      const failed = (error: unknown) => this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Atualização de produto pelo Catálogo falhou');

      if (bySource.size <= REQUESTS_ONE_BY_ONE) {
        for (const [sourceKey, rows] of bySource) {
          try {
            const client = clientOf(rows[0]);
            const external = await client.product(sourceKey.slice('catalogo:'.length));
            await store(sourceKey, external && external.active !== false ? mapItem(external, client.baseUrl) : null);
          } catch (error) {
            failed(error);
            await finish(rows, 'failed');
          }
        }
      } else {
        const items = await this.wholeList([...new Map(claimed.map((row) => [row.branch_id, row])).values()].map((row) => () => clientOf(row)), failed);
        for (const [sourceKey, rows] of bySource) {
          try {
            if (items) await store(sourceKey, items.get(sourceKey) ?? null);
            else await finish(rows, 'failed');
          } catch (error) {
            failed(error);
            await finish(rows, 'failed');
          }
        }
      }
    } finally {
      this.requestsRunning = false;
    }
    if (done > 0) await this.syncImages();
    return done;
  }

  /** A lista inteira do Catálogo, com a primeira chave que responder; nenhuma: null. */
  private async wholeList(clients: (() => CatalogClient)[], failed: (error: unknown) => void): Promise<Map<string, MappedItem> | null> {
    for (const build of clients) {
      try {
        const client = build();
        const response = await client.catalog(null);
        if (response.unchanged) continue;
        return new Map(
          response.items
            .filter((item) => item.active !== false)
            .map((item) => mapItem(item, client.baseUrl))
            .filter((item): item is MappedItem => item !== null)
            .map((item) => [item.sourceKey, item]),
        );
      } catch (error) {
        failed(error);
      }
    }
    return null;
  }

  /** Traz as imagens de um lote de itens vinculados (os arquivos não pedem chave). Devolve quantos ficaram em dia. */
  async syncImages(limit = 50): Promise<number> {
    if (!this.url || this.imagesRunning) return 0;
    this.imagesRunning = true;
    const client = this.client('');
    let done = 0;
    try {
      const due = await this.database.withContext(
        async (db) => (await db.query<{ source_key: string; urls: string[] }>('SELECT * FROM app.catalog_images_due($1)', [limit])).rows,
        WORKER,
      );
      for (const item of due) {
        try {
          const images: PreparedImage[] = [];
          for (const [index, url] of item.urls.slice(0, 5).entries()) {
            const prepared = await prepareImage(await client.image(url), index === 0);
            if (!images.some((image) => image.sha256 === prepared.sha256)) images.push(prepared);
          }
          await this.database.withContext(
            (db) => db.query('SELECT app.catalog_sync_images($1, $2, $3::jsonb)', [item.source_key, item.urls, JSON.stringify(images)]),
            WORKER,
          );
          done += 1;
          countRoutine({ read: 1, changed: 1 });
        } catch (error) {
          countRoutine({ read: 1, failed: 1 });
          // Fica na fila: tenta de novo no próximo lote.
          this.logger.pino.warn({ context: 'CatalogSyncService', sourceKey: item.source_key, err: error }, 'Imagem do Catálogo não veio');
        }
      }
    } finally {
      this.imagesRunning = false;
    }
    return done;
  }

  /**
   * Tabelas fiscais do Catálogo (NCM com a regra de cada estado e NBS com as alíquotas por município):
   * uma chamada a cada uma, com a chave de uma filial (as tabelas são as mesmas para todas). A rotina
   * do dia só baixa a tabela que ainda não veio inteira hoje (o banco decide);
   * "manual" baixa na hora. O banco grava só o que mudou e manda os produtos dos NCMs que mudaram
   * de novo aos caixas.
   */
  async syncFiscalTables(trigger: 'schedule' | 'manual'): Promise<Record<FiscalTable, FiscalTableResult>> {
    const result: Record<FiscalTable, FiscalTableResult> = { ncm: 'failed', nbs: 'failed' };
    if (!this.url || this.tablesRunning) return { ncm: 'busy', nbs: 'busy' };
    this.tablesRunning = true;
    try {
      const keys = await this.database.withContext(
        async (db) => (await db.query<{ branch_id: string; encrypted_key: Buffer }>('SELECT * FROM app.catalog_branch_keys()')).rows,
        WORKER,
      );
      if (keys.length === 0) return { ncm: 'no_key', nbs: 'no_key' };
      for (const kind of ['ncm', 'nbs'] as const) {
        result[kind] = await this.syncFiscalTable(kind, trigger, keys);
      }
    } finally {
      this.tablesRunning = false;
    }
    return result;
  }

  private async syncFiscalTable(
    kind: FiscalTable,
    trigger: 'schedule' | 'manual',
    keys: { branch_id: string; encrypted_key: Buffer }[],
  ): Promise<FiscalTableResult> {
    const started = await this.database.withContext(
      async (db) => (await db.query<{ ok: boolean }>('SELECT app.fiscal_download_start($1, $2) AS ok', [kind, trigger])).rows[0].ok,
      WORKER,
    );
    if (!started) return 'busy';
    const finish = (status: 'ok' | 'failed', total: number, changed: number, message: string | null, seen: string[] | null) =>
      this.database.withContext(
        (db) => db.query('SELECT app.fiscal_download_finish($1, $2, $3, $4, $5, $6)', [kind, status, total, changed, message, seen]),
        WORKER,
      );
    let items: Record<string, unknown>[] | null = null;
    let message = 'Nenhuma chave do Catálogo abriu.';
    for (const key of keys) {
      try {
        const client = this.client(open(key.encrypted_key, keyContext(key.branch_id)).toString('utf8'));
        items = kind === 'ncm' ? await client.ncmTable() : await client.nbsTable();
        break;
      } catch (error) {
        message = error instanceof CatalogUnavailable ? error.message : 'A chave desta filial não abre. Cadastre a chave de novo em Fiscal, na aba Catálogo.';
        this.logger.pino.warn({ context: 'CatalogSyncService', branchId: key.branch_id, table: kind, err: error }, 'Tabela fiscal do Catálogo não veio');
      }
    }
    if (!items) {
      await finish('failed', 0, 0, message, null);
      return 'failed';
    }
    try {
      let changed = 0;
      for (let i = 0; i < items.length; i += TABLE_BATCH) {
        const part = items.slice(i, i + TABLE_BATCH);
        changed += await this.database.withContext(
          async (db) =>
            (await db.query<{ n: number }>(`SELECT app.${kind === 'ncm' ? 'fiscal_ncm_apply' : 'fiscal_nbs_apply'}($1::jsonb) AS n`, [JSON.stringify(part)])).rows[0].n,
          WORKER,
        );
      }
      const digits = kind === 'ncm' ? /^\d{8}$/ : /^\d{9}$/;
      const seen = items.map((item) => String(item.code ?? '').replace(/\D/g, '')).filter((code) => digits.test(code));
      await finish('ok', seen.length, changed, null, seen);
      countRoutine({ read: seen.length, changed });
      this.logger.pino.info({ context: 'CatalogSyncService', table: kind, items: seen.length, changed }, 'Tabela fiscal do Catálogo baixada');
      return 'updated';
    } catch (error) {
      this.logger.pino.warn({ context: 'CatalogSyncService', table: kind, err: error }, 'Tabela fiscal do Catálogo não gravou');
      await finish('failed', 0, 0, 'Erro ao gravar a tabela do Catálogo.', null).catch(() => undefined);
      return 'failed';
    }
  }

  /**
   * Vínculo na hora depois de salvar um produto (cadastro, clone ou troca do código principal): só
   * pelo código de barras principal e só se a rotina diária vincularia o produto. Consulta o código
   * no Catálogo (que guarda o item achado) e vincula. Espera no máximo [waitMs]; o que passar disso
   * termina em segundo plano. Nunca falha: sem resposta, fica para a rotina diária.
   */
  async linkNow(productId: string, waitMs = 4000): Promise<void> {
    const work = (async () => {
      const code = await this.database.withContext(
        async (db) => (await db.query<{ code: string | null }>('SELECT app.catalog_link_code($1) AS code', [productId])).rows[0]?.code ?? null,
      );
      if (!code) return;
      try {
        await this.search(code);
      } catch {
        // Catálogo fora do ar: tenta com o que já está guardado; o resto fica para a rotina diária.
      }
      await this.database.withContext((db) => db.query('SELECT app.catalog_link_product($1)', [productId]));
    })().catch((error: unknown) =>
      this.logger.pino.warn(
        { context: 'CatalogSyncService', reason: error instanceof Error ? error.name : 'desconhecido' },
        'Vínculo na hora com o Catálogo não concluído',
      ),
    );
    let timer: NodeJS.Timeout | undefined;
    await Promise.race([work, new Promise<void>((resolve) => (timer = setTimeout(resolve, waitMs)))]);
    clearTimeout(timer);
  }

  /**
   * Busca do cadastro direto no Catálogo, com a chave da filial principal de quem está cadastrando
   * (no contexto da requisição). Código de barras vai à rota do código (desconhecido lá vira cadastro
   * pendente); texto, à busca. Os itens achados são gravados para poder vincular e voltam as chaves,
   * na ordem do Catálogo. Sem ligação ou sem chave: null (a tela busca no que já está guardado).
   * Sem resposta: lança CatalogUnavailable.
   */
  async search(query: string): Promise<string[] | null> {
    if (!this.url) return null;
    const keys = await this.database.withContext(
      async (db) => (await db.query<{ branch_id: string; encrypted_key: Buffer }>('SELECT * FROM app.user_catalog_key()')).rows,
    );
    if (keys.length === 0) return null;
    let key: string;
    try {
      key = open(keys[0].encrypted_key, keyContext(keys[0].branch_id)).toString('utf8');
    } catch {
      throw new CatalogUnavailable('A chave desta filial não abre. Cadastre a chave de novo em Fiscal, na aba Catálogo.');
    }
    const client = this.client(key);
    const code = query.trim();
    const found = /^\d{8,14}$/.test(code) ? [await client.barcode(code)].filter((item) => item !== null) : await client.search(code);
    const mapped = found
      .filter((item) => item.active !== false)
      .map((item) => mapItem(item, client.baseUrl))
      .filter((item): item is MappedItem => item !== null);
    if (mapped.length) {
      const { failures } = await this.apply(mapped);
      if (failures.length) this.logger.pino.warn({ context: 'CatalogSyncService', failed: failures.length }, 'Itens da busca no Catálogo recusados');
    }
    return mapped.map((item) => item.sourceKey);
  }

  // ===== Preços da concorrência (na hora, nada fica guardado) =====

  /**
   * Preços da concorrência de até 200 produtos, com a chave da filial principal do usuário; a cidade
   * que vem primeiro é a da filial informada (a da nota) ou a da chave. Sem permissão: FA002 (banco).
   */
  async competitorPrices(productIds: string[], branchId: string | null): Promise<CompetitorResult> {
    const rows = await this.database.withContext(
      async (db) =>
        (await db.query<CompetitorLookup>('SELECT * FROM app.competitor_price_lookup($1::uuid[], $2)', [productIds, branchId])).rows,
    );
    return this.competitorFrom(rows[0]);
  }

  /** No PDV (contexto do terminal): um produto, para o operador com a permissão na filial do terminal. */
  async terminalCompetitorPrices(operatorId: string, productId: string): Promise<CompetitorResult> {
    const rows = await this.database.withContext(
      async (db) => (await db.query<CompetitorLookup>('SELECT * FROM app.pdv_competitor_price_lookup($1, $2)', [operatorId, productId])).rows,
    );
    return this.competitorFrom(rows[0]);
  }

  private async competitorFrom(lookup: CompetitorLookup | undefined): Promise<CompetitorResult> {
    if (!this.url || !lookup) throw new AppError('FA228');
    let key: string;
    try {
      key = open(lookup.encrypted_key, keyContext(lookup.key_branch_id)).toString('utf8');
    } catch (error) {
      throw new AppError('FA228', { cause: error });
    }
    const asked = lookup.items
      .map((item) => ({
        key: item.product_id,
        ...(item.external_id && /^\d+$/.test(item.external_id) ? { product_id: Number(item.external_id) } : {}),
        barcodes: item.barcodes,
      }))
      .filter((item) => item.product_id !== undefined || item.barcodes.length > 0);
    let answers: CompetitorAnswer[] = [];
    if (asked.length) {
      try {
        answers = await this.client(key).competitorPrices(asked);
      } catch (error) {
        if (error instanceof CatalogUnavailable) throw new AppError('FA583', { cause: error });
        throw error;
      }
    }
    const byProduct = new Map(answers.map((answer) => [answer.key, answer.prices]));
    return {
      city: lookup.city,
      state: lookup.state,
      items: lookup.items.map((item) => competitorProduct(item.product_id, byProduct.get(item.product_id) ?? [], lookup.city, lookup.state)),
    };
  }

  // ===== Controle por produto (C3-2) =====

  /**
   * Busca no Catálogo o item que o produto segue (vinculado ou bloqueado) e grava; devolve a situação,
   * o item gravado e o cliente (com a chave da filial principal do usuário).
   */
  private async fetchProductItem(productId: string, modes: string[]) {
    if (!this.url) throw new AppError('FA228');
    const state = await this.database.withContext(async (db) =>
      (await db.query<{ s: { mode: string; external_id: string | null } | null }>('SELECT app.product_catalog_state($1) AS s', [productId])).rows[0].s,
    );
    if (!state) throw new AppError('FA006');
    if (!modes.includes(state.mode) || !state.external_id) throw new AppError('FA232');
    const keys = await this.database.withContext(
      async (db) => (await db.query<{ branch_id: string; encrypted_key: Buffer }>('SELECT * FROM app.user_catalog_key()')).rows,
    );
    if (keys.length === 0) throw new AppError('FA228');
    let client: CatalogClient;
    try {
      client = this.client(open(keys[0].encrypted_key, keyContext(keys[0].branch_id)).toString('utf8'));
    } catch (error) {
      throw new AppError('FA228', { cause: error });
    }
    let external: Awaited<ReturnType<CatalogClient['product']>>;
    try {
      external = await client.product(state.external_id);
    } catch (error) {
      throw new AppError('FA235', { cause: error });
    }
    const mapped = external && external.active !== false ? mapItem(external, client.baseUrl) : null;
    if (!mapped) throw new AppError('FA234');
    const { failures } = await this.apply([mapped]);
    if (failures.length) throw new AppError('FA234', { detail: failures[0].reason });
    const itemId = await this.database.withContext(async (db) =>
      (await db.query<{ id: string }>('SELECT id FROM v_catalog_product WHERE source_key = $1', [mapped.sourceKey])).rows[0]?.id,
    );
    if (!itemId) throw new AppError('FA234');
    return { mode: state.mode, itemId, externalId: state.external_id };
  }

  /**
   * "Atualizar pelo Catálogo" no produto. Vinculado: o item vem de novo. Bloqueado: a cópia do produto
   * recebe os dados de agora. A tributação vem da tabela de NCM (não é mais buscada por produto).
   */
  async refreshProduct(productId: string): Promise<{ mode: string }> {
    const { mode, itemId } = await this.fetchProductItem(productId, ['linked', 'blocked']);
    await this.database.withContext((db) => db.query('SELECT app.product_catalog_refreshed($1, $2)', [productId, itemId]));
    if (mode !== 'blocked') await this.syncImages();
    return { mode };
  }

  /** Voltar a seguir o Catálogo: o produto bloqueado volta ao item de lá (buscado agora). */
  async unblockProduct(productId: string): Promise<void> {
    const { itemId } = await this.fetchProductItem(productId, ['blocked']);
    await this.database.withContext((db) => db.query('SELECT app.product_catalog_unblock($1, $2)', [productId, itemId]));
    this.taxesSoon();
  }

  /**
   * Atualizar pelo Catálogo todos os vinculados do grupo: registra em cada produto, busca a lista do
   * Catálogo (uma chamada) e a tributação deles, em segundo plano. Devolve quantos produtos.
   */
  async refreshLinked(): Promise<number> {
    if (!this.url) throw new AppError('FA228');
    const total = await this.database.withContext(async (db) => (await db.query<{ n: number }>('SELECT app.catalog_refresh_linked() AS n')).rows[0].n);
    this.refreshInBackground();
    return total;
  }

  /** "Atualizar agora" da Plataforma: dados e tributação de todos os vinculados, com ou sem estoque. */
  async refreshEverything(): Promise<void> {
    await this.database.withContext((db) => db.query('SELECT app.catalog_refresh_all_taxes()'));
    this.refreshInBackground();
  }

  private refreshInBackground(): void {
    this.lastRefresh = (async () => {
      try {
        await this.sync('manual');
        await this.syncFiscalTables('manual');
        await this.syncImages();
      } catch (error) {
        this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Atualização em lote do Catálogo falhou');
      }
    })();
  }

  /** Andamento de "Refazer vínculos" (nulo: nenhum desde que a API subiu). */
  relinkProgress: RelinkProgress | null = null;

  /** Último "Refazer vínculos" começado (para os testes esperarem). */
  lastRelink: Promise<void> = Promise.resolve();

  /**
   * Refaz os vínculos de cada cliente em segundo plano, um por vez e cada um na sua transação, com o
   * usuário da requisição. Um cliente que falha fica como estava e não para os outros. Devolve false
   * quando já há um em andamento.
   */
  relinkInBackground(groups: { id: string; name: string }[]): boolean {
    if (this.relinkProgress?.running) return false;
    const progress: RelinkProgress = {
      running: true, startedAt: new Date().toISOString(), finishedAt: null, total: groups.length, failed: [], results: [],
    };
    this.relinkProgress = progress;
    this.lastRelink = (async () => {
      for (const group of groups) {
        try {
          const result = await this.database.withContext(
            async (db) => (await db.query<{ r: RelinkGroupResult }>('SELECT app.catalog_relink($1) AS r', [group.id])).rows[0].r,
            { background: true },
          );
          progress.results.push(result);
        } catch (error) {
          progress.failed.push(`${group.name} (código ${codeFromDbError(error) ?? FALLBACK_CODE})`);
          this.logger.pino.error({ context: 'CatalogSyncService', err: error, groupId: group.id }, 'Refazer vínculos com o Catálogo falhou');
        }
      }
      progress.finishedAt = new Date().toISOString();
      progress.running = false;
    })();
    return true;
  }

  /** "Atualizar agora" das tabelas fiscais (Fiscal): baixa em segundo plano. */
  refreshTables(): void {
    this.lastTables = this.syncFiscalTables('manual')
      .then(() => undefined)
      .catch((error) => this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Download das tabelas fiscais falhou'));
  }

  /** Último download pedido pela tela (para os testes esperarem). */
  lastTables: Promise<void> = Promise.resolve();

  /** Última atualização em lote (para os testes esperarem). */
  lastRefresh: Promise<void> = Promise.resolve();

  /**
   * Produto acabou de ser vinculado: as imagens vêm já (em segundo plano). A tributação vem da tabela
   * de NCM, que já está aqui.
   */
  taxesSoon(): void {
    if (!this.url || process.env.CATALOG_WORKER === 'off') return;
    void this.syncImages().catch(() => undefined);
  }
}
