import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { DatabaseService } from '../database.service.js';
import { open, seal } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { CATALOG_KEY, CatalogClient, CatalogUnavailable, catalogUrl, CompetitorAnswer, Fetcher, MappedItem, mapItem } from './catalog-client.js';
import { competitorProduct, CompetitorProduct } from './competitor-prices.js';
import { PreparedImage, prepareImage } from './catalog-images.js';

const WORKER = { worker: 'catalog' };
const BATCH = 500;
/** A rotina confere de hora em hora; o banco só libera a busca da lista uma vez ao dia. */
const SYNC_EVERY_MS = 60 * 60_000;
const IMAGES_EVERY_MS = 5 * 60_000;
const TAXES_EVERY_MS = 5 * 60_000;
const REQUESTS_EVERY_MS = 60_000;
/** Acima disso, uma chamada à lista inteira sai mais barata que uma por produto. */
const REQUESTS_ONE_BY_ONE = 30;
const FIRST_SYNC_MS = 60_000;

type SyncResult = 'busy' | 'unchanged' | 'updated' | 'failed' | 'no_key';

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
 * * As imagens e a tributação dos itens vinculados vêm aos poucos.
 * Sem CATALOG_URL, fica desligada; CATALOG_WORKER=off desliga só a rotina.
 */
@Injectable()
export class CatalogSyncService implements OnApplicationBootstrap, OnModuleDestroy {
  private timers: NodeJS.Timeout[] = [];
  private url: string | null = catalogUrl();
  private fetcher: Fetcher = fetch;
  private imagesRunning = false;

  /**
   * Chave salva começa a cópia na hora (e as imagens e a tributação depois), sem esperar a próxima
   * hora. Desligada com CATALOG_WORKER=off, como a rotina; os testes ligam quando precisam.
   */
  startAfterKey = process.env.CATALOG_WORKER !== 'off';

  /** Última rodada começada por uma chave salva (para os testes esperarem). */
  afterKey: Promise<void> = Promise.resolve();
  private taxesRunning = false;
  private serviceTaxesRunning = false;
  private requestsRunning = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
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
    later(() => this.sync('schedule'), FIRST_SYNC_MS, false);
    later(() => this.sync('schedule'), SYNC_EVERY_MS, true);
    later(() => this.syncRequests().catch((error) => this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Fila do Catálogo falhou')), REQUESTS_EVERY_MS, true);
    later(() => this.syncImages(), IMAGES_EVERY_MS, true);
    later(() => this.syncTaxes(), TAXES_EVERY_MS, true);
    later(() => this.syncServiceTaxes(), TAXES_EVERY_MS, true);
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

  /** Cópia, imagens e tributação, uma depois da outra, em segundo plano (falha fica na situação da cópia). */
  private async refreshAll(): Promise<void> {
    try {
      await this.sync('manual');
      await this.syncImages();
      await this.syncTaxes();
      await this.syncServiceTaxes();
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
   * Atualização do dia: uma chamada só, com a chave de uma filial (a lista é a mesma para todas). Se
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
      const response = await client.catalog(start.etag);
      if (response.unchanged) {
        await finish({ status: 'unchanged', etag: start.etag, items: 0, changed: 0, failed: 0 }, null);
        return 'unchanged';
      }
      const mapped = response.items
        .filter((item) => item.active !== false)
        .map((item) => mapItem(item, client.baseUrl))
        .filter((item): item is MappedItem => item !== null);
      // Só os itens guardados aqui (vinculados ou achados na busca); o resto da lista é descartado.
      const changedItems = mapped.filter((item) => item.sourceKey in start.hashes && start.hashes[item.sourceKey] !== item.hash);
      const { changed, failures } = await this.apply(changedItems);
      const message = failures.length
        ? `${failures.length} item(ns) recusado(s). ${failures.slice(0, 3).map((f) => `${f.sourceKey}: ${f.reason}`).join('; ')}`
        : null;
      // Item recusado não conta como visto: o que já estava aqui continua como estava.
      const refused = new Set(failures.map((f) => f.sourceKey));
      const seen = mapped.map((item) => item.sourceKey).filter((key) => !refused.has(key) || start.hashes[key] !== undefined);
      await finish({ status: 'updated', etag: response.etag, items: changedItems.length, changed, failed: failures.length, message }, seen);
      this.logger.pino.info({ context: 'CatalogSyncService', branchId, items: mapped.length, changed, failed: failures.length }, 'Cópia do Catálogo concluída');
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
    if (done > 0) {
      await this.syncTaxes();
      await this.syncServiceTaxes();
      await this.syncImages();
    }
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
        } catch (error) {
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
   * Tributação de um lote de itens vinculados, em cada estado onde o grupo tem filial com chave (com a
   * chave de uma filial dali). O banco monta a regra dos dois regimes e diz o que não fecha.
   * Devolve quantas buscas foram feitas.
   */
  /**
   * Tributação dos serviços vinculados, em cada município onde o grupo tem filial com chave (com a
   * chave de uma filial dali). Devolve quantas buscas foram feitas.
   */
  async syncServiceTaxes(limit = 200): Promise<number> {
    if (!this.url || this.serviceTaxesRunning) return 0;
    this.serviceTaxesRunning = true;
    let done = 0;
    try {
      const due = await this.database.withContext(
        async (db) =>
          (await db.query<{ catalog_product_id: string; external_id: string; city_code: string; branch_id: string; encrypted_key: Buffer; item_hash: string }>(
            'SELECT * FROM app.catalog_service_tax_due($1)',
            [limit],
          )).rows,
        WORKER,
      );
      for (const row of due) {
        await this.applyServiceTax(row.catalog_product_id, row.external_id, row.city_code, row.branch_id, row.encrypted_key, row.item_hash);
        done += 1;
      }
    } finally {
      this.serviceTaxesRunning = false;
    }
    return done;
  }

  /** Busca e grava a tributação do serviço num município (falha fica gravada com o motivo). */
  private async applyServiceTax(itemId: string, externalId: string, cityCode: string, branchId: string, encrypted: Buffer, hash: string | null) {
    let result: Record<string, unknown>;
    try {
      const key = open(encrypted, keyContext(branchId)).toString('utf8');
      const values = await this.client(key).serviceTax(externalId, cityCode);
      result = values ? { status: 'ok', values } : { status: 'not_found', message: 'O item não está mais no Catálogo.' };
    } catch (error) {
      result = {
        status: 'failed',
        message: error instanceof CatalogUnavailable ? error.message : 'A chave desta filial não abre. Cadastre a chave de novo em Fiscal, na aba Catálogo.',
      };
      this.logger.pino.warn({ context: 'CatalogSyncService', branchId, err: error }, 'Tributação do serviço não veio');
    }
    await this.database.withContext(
      (db) => db.query('SELECT app.catalog_service_tax_apply($1, $2, $3, $4, $5::jsonb)', [itemId, cityCode, branchId, hash, JSON.stringify(result)]),
      WORKER,
    );
  }

  async syncTaxes(limit = 200): Promise<number> {
    if (!this.url || this.taxesRunning) return 0;
    this.taxesRunning = true;
    let done = 0;
    try {
      const due = await this.database.withContext(
        async (db) =>
          (await db.query<{ catalog_product_id: string; external_id: string; state: string; branch_id: string; encrypted_key: Buffer; item_hash: string }>(
            'SELECT * FROM app.catalog_tax_due($1)',
            [limit],
          )).rows,
        WORKER,
      );
      for (const row of due) {
        let result: Record<string, unknown>;
        try {
          const key = open(row.encrypted_key, keyContext(row.branch_id)).toString('utf8');
          const values = await this.client(key).tax(row.external_id, row.state);
          result = values ? { status: 'ok', values } : { status: 'not_found', message: 'O item não está mais no Catálogo.' };
        } catch (error) {
          result = {
            status: 'failed',
            message: error instanceof CatalogUnavailable ? error.message : 'A chave desta filial não abre. Cadastre a chave de novo em Fiscal, na aba Catálogo.',
          };
          this.logger.pino.warn({ context: 'CatalogSyncService', branchId: row.branch_id, err: error }, 'Tributação do Catálogo não veio');
        }
        await this.database.withContext(
          (db) => db.query('SELECT app.catalog_tax_apply($1, $2, $3, $4, $5::jsonb)', [
            row.catalog_product_id, row.state, row.branch_id, row.item_hash, JSON.stringify(result),
          ]),
          WORKER,
        );
        done += 1;
      }
    } finally {
      this.taxesRunning = false;
    }
    return done;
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
        ...(item.external_id && /^d+$/.test(item.external_id) ? { product_id: Number(item.external_id) } : {}),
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
   * "Atualizar pelo Catálogo" no produto. Vinculado: o item e a tributação dele vêm de novo.
   * Bloqueado: a cópia do produto recebe os dados de agora e a tributação de cada estado com chave.
   */
  async refreshProduct(productId: string): Promise<{ mode: string }> {
    const { mode, itemId, externalId } = await this.fetchProductItem(productId, ['linked', 'blocked']);
    const result = await this.database.withContext(async (db) =>
      (await db.query<{ r: { item_id: string; tax_type: string | null; targets: { state: string; branch_id: string }[]; cities: { city_code: string; branch_id: string }[] } }>(
        'SELECT app.product_catalog_refreshed($1, $2) AS r',
        [productId, itemId],
      )).rows[0].r,
    );
    if (mode === 'blocked') {
      const hash = await this.database.withContext(async (db) =>
        (await db.query<{ external_hash: string | null }>('SELECT external_hash FROM v_catalog_product WHERE id = $1', [result.item_id])).rows[0]?.external_hash ?? null,
      );
      const branchKey = (branchId: string) =>
        this.database.withContext(
          async (db) => (await db.query<{ k: Buffer | null }>('SELECT app.catalog_branch_key($1) AS k', [branchId])).rows[0].k,
          WORKER,
        );
      if (result.tax_type === 'service') {
        // Serviço: a tributação da cópia vem por município.
        for (const city of result.cities) {
          const encrypted = await branchKey(city.branch_id);
          if (encrypted) await this.applyServiceTax(result.item_id, externalId, city.city_code, city.branch_id, encrypted, hash);
        }
      }
      for (const target of result.tax_type === 'service' ? [] : result.targets) {
        let taxResult: Record<string, unknown>;
        try {
          const encrypted = await this.database.withContext(
            async (db) => (await db.query<{ k: Buffer | null }>('SELECT app.catalog_branch_key($1) AS k', [target.branch_id])).rows[0].k,
            WORKER,
          );
          if (!encrypted) continue;
          const values = await this.client(open(encrypted, keyContext(target.branch_id)).toString('utf8')).tax(externalId, target.state);
          taxResult = values ? { status: 'ok', values } : { status: 'not_found', message: 'O item não está mais no Catálogo.' };
        } catch (error) {
          taxResult = { status: 'failed', message: error instanceof CatalogUnavailable ? error.message : 'A chave desta filial não abre.' };
          this.logger.pino.warn({ context: 'CatalogSyncService', branchId: target.branch_id, err: error }, 'Tributação da cópia não veio');
        }
        await this.database.withContext(
          (db) => db.query('SELECT app.catalog_tax_apply($1, $2, $3, $4, $5::jsonb)', [result.item_id, target.state, target.branch_id, hash, JSON.stringify(taxResult)]),
          WORKER,
        );
      }
    } else {
      await this.syncTaxes();
      await this.syncServiceTaxes();
      await this.syncImages();
    }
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
        for (let round = 0; round < 50 && (await this.syncTaxes()) > 0; round += 1);
        for (let round = 0; round < 50 && (await this.syncServiceTaxes()) > 0; round += 1);
        await this.syncImages();
      } catch (error) {
        this.logger.pino.warn({ context: 'CatalogSyncService', err: error }, 'Atualização em lote do Catálogo falhou');
      }
    })();
  }

  /** Última atualização em lote (para os testes esperarem). */
  lastRefresh: Promise<void> = Promise.resolve();

  /** Produto acabou de ser vinculado: a tributação dele vem já (em segundo plano), sem esperar a volta. */
  taxesSoon(): void {
    if (!this.url || process.env.CATALOG_WORKER === 'off') return;
    void this.syncTaxes().then(() => this.syncServiceTaxes()).then(() => this.syncImages()).catch(() => undefined);
  }
}
