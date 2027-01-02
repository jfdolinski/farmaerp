import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
  Inject,
  Param,
  Patch,
  Post,
  Query,
  UseGuards,
} from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { verifyPassword } from '../auth/password.js';
import { SessionGuard } from '../auth/session.guard.js';
import {
  asBody,
  Body,
  optionalText,
  requireText,
  requireUuid,
} from '../common/parse.js';
import { CatalogSyncService } from '../catalog/catalog-sync.service.js';
import { DatabaseService, DbClient } from '../database.service.js';
import { catalogImages, withMainImage } from './catalog-images.js';
import { AppError } from '../observability/app-error.js';

const MAX_FRACTION = 9_999_999;

function optionalUuid(body: Body, field: string): string | null {
  const value = body[field];
  return value === undefined || value === null ? null : requireUuid(value);
}

function optionalBoolean(body: Body, field: string): boolean | null {
  const value = body[field];
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value !== 'boolean') {
    throw new AppError('FA005');
  }
  return value;
}

function optionalFraction(body: Body, field: string): number | null {
  const value = body[field];
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value !== 'number' || !Number.isFinite(value) || value > MAX_FRACTION) {
    throw new AppError('FA005');
  }
  return value;
}

function uuidList(body: Body, field: string): string[] {
  const value = body[field];
  if (value === undefined || value === null) {
    return [];
  }
  if (!Array.isArray(value)) {
    throw new AppError('FA005');
  }
  return value.map((item) => requireUuid(item));
}

const MAX_MONEY = 9_999_999_999.99;

/** Mais de dois decimais seria arredondado em silêncio pelo banco, então é recusado aqui. */
function money(value: unknown): number {
  if (
    typeof value !== 'number' ||
    !Number.isFinite(value) ||
    Math.abs(value) > MAX_MONEY ||
    Number(value.toFixed(2)) !== value
  ) {
    throw new AppError('FA005');
  }
  return value;
}

/**
 * Alvos da mudança de status: a rede (network: true) e/ou as filiais marcadas. Status "network" nas
 * filiais = voltar a seguir o status da rede (vai ao banco como vazio). O banco confere o resto.
 */
function statusTargets(body: Body): { network: boolean; branchIds: string[]; status: string | null } {
  const network = optionalBoolean(body, 'network') ?? false;
  const branchIds = uuidList(body, 'branchIds');
  if (!network && branchIds.length === 0) {
    throw new AppError('FA005');
  }
  const status = requireText(body, 'status', 20);
  return { network, branchIds, status: status === 'network' ? null : status };
}

/** Origem do vínculo com o Catálogo informada pela tela: busca automática pelo código de barras ou à mão. */
function catalogSource(body: Body): 'manual' | 'barcode' | null {
  const value = body.catalogSource;
  if (value === undefined || value === null || value === '') return null;
  if (value !== 'manual' && value !== 'barcode') throw new AppError('FA005');
  return value;
}

function searchKind(value: unknown): 'search' | 'lookup' {
  if (value !== 'search' && value !== 'lookup') throw new AppError('FA005');
  return value;
}

/** A busca que levou ao item do Catálogo no cadastro novo; fica na auditoria do produto. */
function catalogLookup(body: Body): { kind: 'search' | 'lookup'; query: string; resultCount: number } | null {
  const value = body.catalogLookup;
  if (value === undefined || value === null) return null;
  if (typeof value !== 'object' || Array.isArray(value)) throw new AppError('FA005');
  const lookup = value as Body;
  const resultCount = lookup.resultCount;
  if (typeof resultCount !== 'number' || !Number.isInteger(resultCount) || resultCount < 0 || resultCount > 1000) {
    throw new AppError('FA005');
  }
  return { kind: searchKind(lookup.kind), query: requireText(lookup, 'query', 200), resultCount };
}

/** Tipos do produto (o banco confere e trava o tipo depois da primeira movimentação). */
const PRODUCT_KINDS = ['resale', 'internal_use', 'gift', 'fixed_asset', 'service'];
function productKind(value: unknown): string | undefined {
  if (value === undefined || value === null || value === '') return undefined;
  if (typeof value !== 'string' || !PRODUCT_KINDS.includes(value)) throw new AppError('FA693');
  return value;
}

const DATE = /^\d{4}-\d{2}-\d{2}$/;
/** Dia de um filtro (AAAA-MM-DD); vazio: sem filtro. Dia que não existe (31/02) é recusado. */
function filterDay(value: unknown): string | null {
  if (value === undefined || value === '') return null;
  if (typeof value !== 'string' || !DATE.test(value)) throw new AppError('FA005');
  const parsed = new Date(`${value}T00:00:00Z`);
  if (Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== value || value < '1900') throw new AppError('FA005');
  return value;
}

const productData = (body: Body) => ({
  catalogProductId: optionalUuid(body, 'catalogProductId'),
  displayName: requireText(body, 'displayName', 200),
  ownManufacturer: optionalText(body, 'ownManufacturer', 200),
  categoryId: optionalUuid(body, 'categoryId'),
  commissionGroupId: optionalUuid(body, 'commissionGroupId'),
  pricingGroupId: optionalUuid(body, 'pricingGroupId'),
  priceFamilyId: optionalUuid(body, 'priceFamilyId'),
  // Só quando veio: quem não conhece o campo não apaga o grupo de compra.
  ...(body.purchaseGroupId === undefined ? {} : { purchaseGroupId: optionalUuid(body, 'purchaseGroupId') }),
  usesPmc: optionalBoolean(body, 'usesPmc'),
  onlineSaleBlocked: optionalBoolean(body, 'onlineSaleBlocked'),
  fractionQuantity: optionalFraction(body, 'fractionQuantity'),
  // Sigla da lista fixa (UN, CX, KG...); o banco confere. Vazia: UN no cadastro, a atual na alteração.
  unit: optionalText(body, 'unit', 10),
  // Só quando veio: quem não conhece o campo não desmarca o vendido por peso.
  ...(body.soldByWeight === undefined ? {} : { soldByWeight: optionalBoolean(body, 'soldByWeight') }),
  // Vazio: revenda no cadastro, o atual na alteração.
  kind: productKind(body.kind),
  catalogSource: catalogSource(body),
});

const barcodeOptions = (body: Body) => ({
  sendsToSupplier: optionalBoolean(body, 'sendsToSupplier'),
  scanEnabled: optionalBoolean(body, 'scanEnabled'),
  fractionQuantity: optionalFraction(body, 'fractionQuantity'),
  channels: uuidList(body, 'channels'),
});

/** Cadastro de produtos. As regras e as permissões ficam no banco. */
@Controller('admin')
@UseGuards(SessionGuard)
export class ProductsController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(CatalogSyncService) private readonly catalogSync: CatalogSyncService,
  ) {}

  private call(sql: string, params: unknown[]) {
    return this.database.withContext(async (client) => {
      await client.query(sql, params);
      return { status: 'ok' };
    });
  }

  /** Depois de salvar: vínculo na hora pelo código principal (nunca falha o salvamento). */
  private async linkNow(productId: string) {
    await this.catalogSync.linkNow(productId).catch(() => undefined);
  }

  private async linkByBarcode(barcodeId: string) {
    const productId = await this.database
      .withContext(async (client) => (await client.query<{ product_id: string }>('SELECT product_id FROM v_product_barcode WHERE id = $1', [barcodeId])).rows[0]?.product_id)
      .catch(() => undefined);
    if (productId) await this.linkNow(productId);
  }

  private create(sql: string, params: unknown[]) {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>(sql, params);
      return { id: rows[0].id };
    });
  }

  @Get('products')
  search(
    @Query('q') query?: string,
    @Query('inativos') inactive?: string,
    @Query('tipo') kind?: string,
    @Query('curva') curve?: string,
    @Query('cadastro_de') createdFrom?: string,
    @Query('cadastro_ate') createdTo?: string,
    @Query('atualizacao_de') updatedFrom?: string,
    @Query('atualizacao_ate') updatedTo?: string,
  ) {
    if (query !== undefined && (typeof query !== 'string' || query.length > 200)) {
      throw new AppError('FA005');
    }
    // Curva ABC em alguma filial que a pessoa vê; "none" são os produtos sem curva.
    if (curve !== undefined && curve !== '' && !['A', 'B', 'C', 'D', 'none'].includes(curve)) {
      throw new AppError('FA005');
    }
    const kindFilter = productKind(kind) ?? null;
    const days = [createdFrom, createdTo, updatedFrom, updatedTo].map(filterDay);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query(
        'SELECT * FROM app.search_products($1, 50, $2, $3, $4, $5, $6, $7, $8)',
        [query ?? '', inactive === '1', kindFilter, curve || null, ...days],
      );
      return withMainImage(client, rows, 'catalog_product_id');
    });
  }

  @Get('products/:id')
  detail(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query(
        `SELECT p.id, p.code, p.display_name, p.catalog_product_id, p.own_manufacturer, p.category_id,
                p.commission_group_id, p.pricing_group_id, p.price_family_id, p.purchase_group_id, p.uses_pmc,
                p.online_sale_blocked, p.fraction_quantity, p.unit, p.sold_by_weight, p.kind,
                app.product_kind_locked(p.id) AS kind_locked,
                cp.name AS catalog_name, cp.active_ingredient, m.name AS catalog_manufacturer,
                cp.brand AS catalog_brand, cp.department AS catalog_department,
                cp.ms_registration, cp.controlled_class, cp.ncm, cp.cest,
                p.tax_origin, p.own_ncm, p.own_cest, p.own_nbs, cp.tax_origin AS catalog_tax_origin,
                app.product_catalog_state(p.id) AS catalog_state,
                cp.external_details AS catalog_details, cp.tax_type AS catalog_tax_type,
                p.cloned_from_id, src.code AS cloned_from_code, src.display_name AS cloned_from_name
           FROM v_product p
           LEFT JOIN v_catalog_product cp ON cp.id = p.catalog_product_id
           LEFT JOIN v_catalog_manufacturer m ON m.id = cp.manufacturer_id
           LEFT JOIN v_product src ON src.id = p.cloned_from_id
          WHERE p.id = $1`,
        [productId],
      );
      if (rows.length === 0) {
        throw new AppError('FA006');
      }
      const barcodes = await client.query(
        `SELECT b.id, b.code, b.is_internal, b.is_primary, b.sends_to_supplier, b.scan_enabled,
                b.fraction_quantity,
                app.effective_fraction(b.product_id, b.id) AS effective_fraction,
                COALESCE(
                  (SELECT array_agg(bc.channel_id)
                     FROM v_product_barcode_channel bc
                    WHERE bc.barcode_id = b.id),
                  '{}'
                ) AS channels
           FROM v_product_barcode b
          WHERE b.product_id = $1
          ORDER BY b.is_primary DESC, b.code`,
        [productId],
      );
      const grid = await client.query(
        `SELECT g.*, a.sellable, a.auto_purchase, a.notice, a.sellable_quantity
           FROM app.product_branch_grid($1) g
           LEFT JOIN LATERAL app.product_availability($1, g.branch_id) a ON true`,
        [productId],
      );
      const pmc = await client.query(
        `SELECT pm.state, pm.pmc_region, pm.value, pm.source, pm.created_at, u.name AS author, NULL::numeric AS full_value, NULL::numeric AS factor
           FROM v_product_pmc pm
           LEFT JOIN v_user_account u ON u.id = pm.updated_by
          WHERE pm.product_id = $1
         UNION ALL
         SELECT cm.state, cm.pmc_region, app.catalog_unit_price(p.id, cm.value), 'catalog', cm.created_at, NULL,
                cm.value, app.primary_barcode_factor(p.id)
           FROM v_catalog_product_pmc cm
           JOIN v_product p ON p.catalog_product_id = cm.catalog_product_id
          WHERE p.id = $1
          ORDER BY created_at DESC
          LIMIT 50`,
        [productId],
      );
      const prices = await client.query(
        `SELECT pp.branch_id, b.name AS branch_name, pp.price, pp.reason, pp.created_at, u.name AS author
           FROM v_product_price pp
           LEFT JOIN v_branch b ON b.id = pp.branch_id
           LEFT JOIN v_user_account u ON u.id = pp.updated_by
          WHERE pp.product_id = $1
          ORDER BY pp.created_at DESC, pp.id DESC
          LIMIT 50`,
        [productId],
      );
      const events = await client.query(
        `SELECT b.name AS branch_name, e.branch_id IS NULL AS network, e.follows_network,
                e.old_status, e.new_status, e.reason, e.created_at, u.name AS author
           FROM v_product_status_event e
           LEFT JOIN v_product_branch_status s ON s.id = e.product_branch_status_id
           LEFT JOIN v_product_network_status n ON n.id = e.product_network_status_id
           LEFT JOIN v_branch b ON b.id = e.branch_id
           LEFT JOIN v_user_account u ON u.id = e.updated_by
          WHERE COALESCE(s.product_id, n.product_id) = $1
          ORDER BY e.created_at DESC, e.id DESC
          LIMIT 50`,
        [productId],
      );
      // Status padrão da rede: as filiais sem status próprio seguem este.
      const network = await client.query<{ status: string }>(
        'SELECT status FROM v_product_network_status WHERE product_id = $1',
        [productId],
      );
      const images = await catalogImages(client, [rows[0].catalog_product_id as string | null]);
      return {
        ...rows[0],
        network_status: network.rows[0]?.status ?? null,
        images: images.map(({ id: imageId, is_main: isMain, width, height }) => ({ id: imageId, is_main: isMain, width, height })),
        barcodes: barcodes.rows,
        grid: grid.rows,
        pmc: pmc.rows,
        prices: prices.rows,
        status_events: events.rows,
      };
    });
  }

  /** Regra em vigor em cada filial que o usuário enxerga. A regra de escolha fica no banco. */
  @Get('products/:id/tax')
  tax(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query(
        // A última coluna de mesmo nome vence: a data sai como texto, sem passar por fuso.
        `SELECT b.id AS branch_id, b.name AS branch_name, r.*, r.valid_from::text AS valid_from
           FROM v_branch b
           CROSS JOIN LATERAL app.resolve_product_tax($1, b.id) r
          ORDER BY b.name`,
        [productId],
      );
      if (rows.length === 0) {
        throw new AppError('FA006');
      }
      return rows;
    });
  }

  /** Tributação do serviço em cada filial, pelo município dela (o que veio do Catálogo). */
  @Get('products/:id/service-tax')
  serviceTax(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.product_service_tax($1)', [productId]);
      if (rows.length === 0) throw new AppError('FA006');
      return rows;
    });
  }

  /** Preço: sem filial ou na loja referência, muda em todas; em outra filial, só nela (vazio volta ao de todas). */
  @Post('products/:id/prices')
  setPrice(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const price = body.price === null ? null : money(body.price);
    return this.create('SELECT app.set_product_price($1, $2, $3, $4) AS id', [
      requireUuid(id),
      optionalUuid(body, 'branchId'),
      price,
      optionalText(body, 'reason', 500),
    ]);
  }

  /** Descontos, cupons e regras que alcançam o produto, por situação. Permissão e alcance no banco. */
  @Get('products/:id/conditions')
  conditions(@Param('id') id: string, @Query('status') status = 'active', @Query('page') page = '1') {
    const productId = requireUuid(id);
    if (!/^[1-9]\d{0,5}$/.test(page)) throw new AppError('FA005');
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: unknown }>('SELECT app.product_conditions($1, $2, $3) AS result', [productId, status, Number(page)]);
      return rows[0].result;
    });
  }

  /**
   * Histórico de preços numa lista só (preço, margem, custo de referência, PMC, custo da compra e
   * custo médio), do mais novo para o mais antigo. `desde` (aaaa-mm-dd, horário de Brasília) limita o
   * começo; sem ele, vem tudo (até 500 mudanças). Quem pode ver cada tipo fica no banco.
   */
  @Get('products/:id/price-history')
  priceHistory(@Param('id') id: string, @Query('desde') since?: string) {
    const productId = requireUuid(id);
    // A volta pela data confere o dia: 2026-02-31 viraria 03/03 e passaria.
    const valid = (text: string) =>
      /^\d{4}-\d{2}-\d{2}$/.test(text) && new Date(`${text}T12:00:00Z`).toISOString().slice(0, 10) === text;
    if (since !== undefined && !valid(since)) {
      throw new AppError('FA005');
    }
    return this.database.withContext(async (client) =>
      (await client.query(
        'SELECT occurred_at, kind, place, before_value, after_value, origin, author FROM app.product_price_history($1, $2)',
        [productId, since === undefined ? null : `${since}T00:00:00-03:00`],
      )).rows,
    );
  }

  /** Margem (sobre o preço) e custo de referência de cada filial, a loja referência e o histórico. */
  @Get('products/:id/pricing')
  pricing(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.product_pricing($1) AS p', [productId])).rows[0].p,
    );
  }

  /**
   * Linha da aba Preços e PMC numa gravação só: o que mudou entre preço, margem e custo. Na loja
   * referência muda todas as filiais; em outra, só nela (regra no banco).
   */
  @Post('products/:id/price-row')
  async savePriceRow(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const productId = requireUuid(id);
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branchId);
    const data: Record<string, number | null> = {};
    if (body.price !== undefined) data.price = body.price === null ? null : money(body.price);
    if (body.margin !== undefined) data.margin = money(body.margin);
    if (body.cost !== undefined) {
      const cost = body.cost;
      if (typeof cost !== 'number' || !Number.isFinite(cost) || Number(cost.toFixed(6)) !== cost) throw new AppError('FA005');
      data.cost = cost;
    }
    if (Object.keys(data).length === 0) throw new AppError('FA005');
    await this.database.withContext((client) =>
      client.query('SELECT app.save_product_price_row($1, $2, $3::jsonb, $4)', [
        productId,
        branchId,
        JSON.stringify(data),
        optionalText(body, 'reason', 200),
      ]),
    );
    return { status: 'ok' };
  }

  /** Margem e custo de todas (sem filial ou na loja referência) ou só da filial; um dos dois pode ficar vazio. */
  @Post('products/:id/pricing')
  setPricing(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const percent = (value: unknown) => {
      if (value === null || value === undefined || value === '') return null;
      if (typeof value !== 'number' || !Number.isFinite(value) || Number(value.toFixed(2)) !== value) throw new AppError('FA005');
      return value;
    };
    const cost = (value: unknown) => {
      if (value === null || value === undefined || value === '') return null;
      if (typeof value !== 'number' || !Number.isFinite(value) || Number(value.toFixed(6)) !== value) throw new AppError('FA005');
      return value;
    };
    return this.create('SELECT app.set_product_pricing($1, $2, $3, $4, $5) AS id', [
      requireUuid(id),
      optionalUuid(body, 'branchId'),
      percent(body.margin),
      cost(body.cost),
      optionalText(body, 'reason', 200),
    ]);
  }

  /** "Respeita PMC" do produto, pelas telas de preço (sem passar pelo cadastro inteiro). */
  @Post('products/:id/uses-pmc')
  @HttpCode(200)
  setUsesPmc(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const usesPmc = optionalBoolean(body, 'usesPmc');
    if (usesPmc === null) throw new AppError('FA005');
    const productId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ changed: boolean }>('SELECT app.set_product_uses_pmc($1, $2) AS changed', [
        productId,
        usesPmc,
      ]);
      return { changed: rows[0].changed };
    });
  }

  @Post('products/:id/pmc')
  addPmc(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.create('SELECT app.add_product_pmc($1, $2, $3, $4) AS id', [
      requireUuid(id),
      requireText(body, 'state', 2),
      optionalText(body, 'region', 30),
      money(body.value),
    ]);
  }

  /** Status da rede e/ou das filiais marcadas, de uma vez; "network" faz as filiais seguirem a rede. */
  @Post('products/:id/status')
  @HttpCode(200)
  setStatus(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const targets = statusTargets(body);
    return this.call('SELECT app.set_product_status($1, $2, $3, $4, $5)', [
      requireUuid(id),
      targets.network,
      targets.branchIds,
      targets.status,
      optionalText(body, 'reason', 500),
    ]);
  }

  /** O banco confere a permissão; a senha só a API consegue conferir, porque o Argon2 fica aqui. */
  @Post('products/:id/reactivate')
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async reactivate(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const productId = requireUuid(id);
    const targets = statusTargets(body);
    const reason = optionalText(body, 'reason', 500);
    const password = requireText(body, 'password', 200);

    const currentHash = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ hash: string | null }>(
        'SELECT app.current_password_hash() AS hash',
      );
      return rows[0].hash;
    });
    if (!currentHash || !(await verifyPassword(currentHash, password))) {
      throw new AppError('FA409');
    }
    return this.call('SELECT app.reactivate_product($1, $2, $3, $4, $5)', [
      productId,
      targets.network,
      targets.branchIds,
      targets.status,
      reason,
    ]);
  }

  @Post('branches/:id/location')
  @HttpCode(200)
  setBranchLocation(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.call('SELECT app.set_branch_location($1, $2, $3)', [
      requireUuid(id),
      optionalText(body, 'state', 2),
      optionalText(body, 'region', 30),
    ]);
  }

  @Post('products')
  async createProduct(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const data = {
      ...productData(body),
      barcode: requireText(body, 'barcode', 30),
      barcodeIsInternal: optionalBoolean(body, 'barcodeIsInternal'),
      catalogLookup: catalogLookup(body),
    };
    const created = await this.create('SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify(data),
    ]);
    // Vinculado ao Catálogo: a tributação e as imagens vêm já, sem esperar a volta da rotina.
    if (data.catalogProductId) this.catalogSync.taxesSoon();
    // Sem vínculo: tenta na hora pelo código de barras principal.
    else await this.linkNow(created.id);
    return created;
  }

  /**
   * Clona o cadastro: o banco copia tudo menos códigos de barras, fornecedores, MS, estoque e
   * histórico. Sem código de barras informado, o clone ganha um código interno.
   */
  @Post('products/:id/clone')
  async cloneProduct(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const productId = requireUuid(id);
    const body = asBody(rawBody);
    const barcode = optionalText(body, 'barcode', 30);
    const data = {
      displayName: requireText(body, 'displayName', 200),
      barcode,
      barcodeIsInternal: barcode ? optionalBoolean(body, 'barcodeIsInternal') : null,
    };
    const cloned = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: Record<string, unknown> }>('SELECT app.clone_product($1, $2::jsonb) AS r', [
        productId,
        JSON.stringify(data),
      ]);
      return rows[0].r;
    });
    if (typeof cloned.id === 'string') await this.linkNow(cloned.id);
    return cloned;
  }

  @Patch('products/:id')
  async updateProduct(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const productId = requireUuid(id);
    const data = productData(asBody(rawBody));
    const result = await this.call('SELECT app.update_product($1, $2::jsonb)', [
      productId,
      JSON.stringify(data),
    ]);
    if (data.catalogProductId) this.catalogSync.taxesSoon();
    return result;
  }

  /** Origem, NCM, CEST e NBS do cadastro: só muda o que vier no pedido, e vazio limpa. */
  @Patch('products/:id/tax-info')
  updateTaxInfo(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const productId = requireUuid(id);
    const body = asBody(rawBody);
    const data: Record<string, string> = {};
    for (const key of ['taxOrigin', 'ownNcm', 'ownCest', 'ownNbs']) {
      if (key in body) data[key] = optionalText(body, key, 20) ?? '';
    }
    return this.call('SELECT app.set_product_tax_info($1, $2::jsonb)', [productId, JSON.stringify(data)]);
  }

  @Post('products/:id/barcodes')
  async addBarcode(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const productId = requireUuid(id);
    const body = asBody(rawBody);
    const data = {
      ...barcodeOptions(body),
      code: requireText(body, 'code', 30),
      isInternal: optionalBoolean(body, 'isInternal'),
    };
    const created = await this.create('SELECT app.add_barcode($1, $2::jsonb) AS id', [
      productId,
      JSON.stringify(data),
    ]);
    await this.linkNow(productId);
    return created;
  }

  @Patch('barcodes/:id')
  async updateBarcode(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const barcodeId = requireUuid(id);
    const data = barcodeOptions(asBody(rawBody));
    const result = await this.call('SELECT app.update_barcode($1, $2::jsonb)', [
      barcodeId,
      JSON.stringify(data),
    ]);
    await this.linkByBarcode(barcodeId);
    return result;
  }

  @Post('barcodes/:id/primary')
  @HttpCode(200)
  async setPrimary(@Param('id') id: string) {
    const barcodeId = requireUuid(id);
    const result = await this.call('SELECT app.set_primary_barcode($1)', [barcodeId]);
    await this.linkByBarcode(barcodeId);
    return result;
  }

  @Post('barcodes/:id/remove')
  @HttpCode(200)
  removeBarcode(@Param('id') id: string) {
    return this.call('SELECT app.remove_barcode($1)', [requireUuid(id)]);
  }

  /**
   * Consulta ao Catálogo para preencher o cadastro. Feita na tela de um produto (productId), fica na
   * auditoria dele: `search` é a busca manual; `lookup`, a automática pelo código de barras.
   */
  @Get('catalog')
  async catalog(@Query('q') query?: string, @Query('productId') productId?: string, @Query('kind') kind?: string) {
    if (query !== undefined && (typeof query !== 'string' || query.length > 200)) {
      throw new AppError('FA005');
    }
    const product = productId === undefined ? null : requireUuid(productId);
    const searchType = product ? searchKind(kind ?? 'search') : null;
    // Busca direta no Catálogo (fora da transação da busca); sem ligação, sem chave ou sem resposta,
    // procura no que já está guardado aqui (os vinculados e os achados hoje).
    const text = query?.trim() ?? '';
    let keys: string[] | null = null;
    if (text.length >= 2 && this.catalogSync.configured) {
      try {
        keys = await this.catalogSync.search(text);
      } catch {
        keys = null;
      }
    }
    const search = (client: DbClient) =>
      (keys
        ? client.query<{ id: string; barcodes: string[] }>('SELECT * FROM app.catalog_items($1)', [keys])
        : client.query<{ id: string; barcodes: string[] }>('SELECT * FROM app.search_catalog($1)', [query ?? ''])
      ).then((r) => r.rows);
    return this.database.withContext(async (client) => {
      const rows = await search(client);
      if (product && searchType && query?.trim()) {
        // Na automática, o item achado é o que tem exatamente este código.
        const found = searchType === 'lookup' ? rows.filter((row) => row.barcodes.includes(query.trim())) : rows;
        await client.query('SELECT app.record_catalog_search($1, $2, $3, $4, $5)', [
          product,
          searchType,
          query,
          found.length,
          searchType === 'lookup' && found.length === 1 ? found[0].id : null,
        ]);
      }
      return withMainImage(client, rows, 'id');
    });
  }

  /** Bloquear a atualização pelo Catálogo: o produto fica com a cópia do item de hoje. */
  @Post('products/:id/catalog/block')
  @HttpCode(200)
  blockCatalog(@Param('id') id: string) {
    return this.call('SELECT app.product_catalog_block($1)', [requireUuid(id)]);
  }

  /** Desvincular do Catálogo: os dados e a tributação de hoje ficam como próprios do produto. */
  @Post('products/:id/catalog/detach')
  @HttpCode(200)
  detachCatalog(@Param('id') id: string) {
    return this.call('SELECT app.product_catalog_detach($1)', [requireUuid(id)]);
  }

  /** Atualizar pelo Catálogo agora (vinculado ou bloqueado), direto na API do Catálogo. */
  @Post('products/:id/catalog/refresh')
  @HttpCode(200)
  async refreshCatalog(@Param('id') id: string) {
    const { mode } = await this.catalogSync.refreshProduct(requireUuid(id));
    return { status: 'ok', mode };
  }

  /** Voltar a seguir o Catálogo (o bloqueado volta ao item de lá). */
  @Post('products/:id/catalog/unblock')
  @HttpCode(200)
  async unblockCatalog(@Param('id') id: string) {
    await this.catalogSync.unblockProduct(requireUuid(id));
    return { status: 'ok' };
  }

  /**
   * Tela do produto sem Catálogo, depois da busca pelo código principal (que guarda o item achado):
   * vincula agora, com as regras da rotina, ou devolve o motivo (app.catalog_link_open).
   */
  @Post('products/:id/catalog/link-now')
  @HttpCode(200)
  linkCatalogNow(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.catalog_link_open($1) AS r', [productId])).rows[0].r,
    );
  }

  /** Atualizar pelo Catálogo todos os produtos vinculados do grupo (em segundo plano). */
  @Post('catalog/refresh-linked')
  @HttpCode(202)
  async refreshLinked() {
    return { products: await this.catalogSync.refreshLinked() };
  }

  /** Auditoria do Catálogo no produto: buscas e vínculos, do mais novo para o mais antigo. */
  @Get('products/:id/catalog-history')
  catalogHistory(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.product_catalog_history($1)', [productId]);
      return rows;
    });
  }

  @Get('product-structure')
  structure() {
    return this.database.withContext(async (client) => {
      const categories = await client.query(
        'SELECT id, parent_id, level, name, price_change_min::float8, price_change_max::float8 FROM v_product_category ORDER BY level, name',
      );
      const groups = await client.query(
        'SELECT id, kind, name FROM v_product_group ORDER BY kind, name',
      );
      // Os responsáveis dos grupos de compra e quem pode ser escolhido (vazio para quem não cadastra).
      const purchase = await client.query<{ r: { responsibles: unknown[]; people: unknown[] } }>(
        'SELECT app.purchase_group_people() AS r',
      );
      const channels = await client.query(
        'SELECT id, name FROM v_sales_channel ORDER BY name',
      );
      // Unidades de medida aceitas no cadastro (lista fixa do banco).
      const units = await client.query('SELECT code, name, fractional FROM app.measure_units()');
      return {
        categories: categories.rows,
        groups: groups.rows,
        channels: channels.rows,
        units: units.rows,
        ...purchase.rows[0].r,
      };
    });
  }

  @Post('product-categories')
  createCategory(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.create('SELECT app.create_product_category($1, $2) AS id', [
      optionalUuid(body, 'parentId'),
      requireText(body, 'name', 100),
    ]);
  }

  @Patch('product-categories/:id')
  renameCategory(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.call('SELECT app.rename_product_category($1, $2)', [
      requireUuid(id),
      requireText(asBody(rawBody), 'name', 100),
    ]);
  }

  /** Intervalo de alteração de preço do nível: os dois valores, ou os dois vazios para tirar. */
  @Patch('product-categories/:id/price-range')
  setCategoryPriceRange(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const value = (field: string) => (body[field] === undefined || body[field] === null ? null : money(body[field]));
    return this.call('SELECT app.set_category_price_range($1, $2, $3)', [requireUuid(id), value('min'), value('max')]);
  }

  @Post('product-categories/:id/delete')
  @HttpCode(200)
  deleteCategory(@Param('id') id: string) {
    return this.call('SELECT app.delete_product_category($1)', [requireUuid(id)]);
  }

  @Post('product-groups')
  createGroup(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (body.kind === 'purchase') {
      return this.create('SELECT app.save_purchase_group(NULL, $1, $2) AS id', [
        requireText(body, 'name', 100),
        optionalUuid(body, 'responsibleUserId'),
      ]);
    }
    return this.create('SELECT app.create_product_group($1, $2) AS id', [
      requireText(body, 'kind', 20),
      requireText(body, 'name', 100),
    ]);
  }

  @Patch('product-groups/:id')
  renameGroup(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    // Grupo de compra: o nome e o responsável vão juntos.
    if (body.responsibleUserId !== undefined) {
      return this.call('SELECT app.save_purchase_group($1, $2, $3)', [
        requireUuid(id),
        requireText(body, 'name', 100),
        optionalUuid(body, 'responsibleUserId'),
      ]);
    }
    return this.call('SELECT app.rename_product_group($1, $2)', [
      requireUuid(id),
      requireText(body, 'name', 100),
    ]);
  }

  @Post('product-groups/:id/delete')
  @HttpCode(200)
  deleteGroup(@Param('id') id: string) {
    return this.call('SELECT app.delete_product_group($1)', [requireUuid(id)]);
  }

  @Post('sales-channels')
  createChannel(@RequestBody() rawBody: unknown) {
    return this.create('SELECT app.create_sales_channel($1) AS id', [
      requireText(asBody(rawBody), 'name', 100),
    ]);
  }

  @Patch('sales-channels/:id')
  renameChannel(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.call('SELECT app.rename_sales_channel($1, $2)', [
      requireUuid(id),
      requireText(asBody(rawBody), 'name', 100),
    ]);
  }

  @Post('sales-channels/:id/delete')
  @HttpCode(200)
  deleteChannel(@Param('id') id: string) {
    return this.call('SELECT app.delete_sales_channel($1)', [requireUuid(id)]);
  }
}
