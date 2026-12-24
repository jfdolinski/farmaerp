import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Post, Put, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAYS = ['periodDays', 'aIntervalDays', 'bIntervalDays', 'cIntervalDays', 'dIntervalDays'] as const;
const MINS = ['aMin', 'bMin', 'cMin', 'dMin'] as const;
const WEEK = ['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'holiday'] as const;
const MODES = ['full', 'half', 'closed'];
const DATE = /^\d{4}-\d{2}-\d{2}$/;

/** As quatro faixas (média mensal mínima de cada curva), com até duas casas. O banco confere a ordem. */
function mins(body: Record<string, unknown>): Record<string, number> {
  const data: Record<string, number> = {};
  for (const field of MINS) {
    const value = body[field];
    if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 999999) throw new AppError('FA584');
    data[field] = Math.round(value * 100) / 100;
  }
  return data;
}

/** Período, data final e expediente de uma simulação. O banco confere os intervalos. */
function windowData(body: Record<string, unknown>): Record<string, unknown> {
  const data: Record<string, unknown> = {};
  if (typeof body.periodDays !== 'number' || !Number.isInteger(body.periodDays) || body.periodDays < 0 || body.periodDays > 999) throw new AppError('FA584');
  data.periodDays = body.periodDays;
  if (body.endOn !== undefined && body.endOn !== null) {
    if (typeof body.endOn !== 'string' || !DATE.test(body.endOn)) throw new AppError('FA584');
    data.endOn = body.endOn;
  }
  if (body.calendar !== undefined && body.calendar !== null) {
    const calendar = asBody(body.calendar);
    const modes: Record<string, string> = {};
    for (const field of WEEK) {
      const mode = calendar[field];
      if (typeof mode !== 'string' || !MODES.includes(mode)) throw new AppError('FA584');
      modes[field] = mode;
    }
    data.calendar = modes;
  }
  return data;
}

/** Corte das vendas atípicas: sensibilidade, piso e vendas mínimas no período. O banco confere os intervalos. */
function cutData(body: Record<string, unknown>): Record<string, number> {
  const data: Record<string, number> = {};
  for (const field of ['sensitivity', 'floor', 'minSales'] as const) {
    const value = body[field];
    if (value === undefined || value === null) continue;
    if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 999999) throw new AppError('FA253');
    data[field] = field === 'sensitivity' ? Math.round(value * 10) / 10 : value;
  }
  return data;
}

/** Dias de cobertura das quatro curvas (mínimo e máximo). O banco confere os intervalos e a ordem. */
const COVERAGE = ['aMin', 'aMax', 'bMin', 'bMax', 'cMin', 'cMax', 'dMin', 'dMax'] as const;
/** Tipos de mudança da auditoria do estoque do produto. */
const AUDIT_TYPES = ['curve', 'minimum', 'maximum', 'average', 'facing', 'financing', 'lock'];
const AUDIT_PER_PAGE = 50;

function coverageDays(raw: unknown): Record<string, number> {
  const body = asBody(raw);
  const data: Record<string, number> = {};
  for (const field of COVERAGE) {
    const value = body[field];
    if (typeof value !== 'number' || !Number.isInteger(value) || value < 0 || value > 999) throw new AppError('FA254');
    data[field] = value;
  }
  return data;
}
const STATUSES = ['no_curve', 'no_days', 'below', 'within', 'above'];

/**
 * Curva ABC de produtos por filial, com o expediente e os feriados que entram na conta dos dias úteis.
 * O banco confere quem vê e quem configura.
 */
@Controller('admin/product-abc')
@UseGuards(SessionGuard)
export class ProductAbcController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Parâmetros, expediente, período de agora e contagem por curva das filiais que a pessoa vê. */
  @Get('settings')
  settings() {
    return this.database.withContext(async (client) => (await client.query('SELECT * FROM app.product_abc_settings()')).rows);
  }

  @Put('settings/:branchId')
  @HttpCode(200)
  async save(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const body = asBody(rawBody);
    const data: Record<string, number> = mins(body);
    for (const field of DAYS) {
      const value = body[field];
      if (typeof value !== 'number' || !Number.isInteger(value) || value < 0 || value > 999) throw new AppError('FA584');
      data[field] = value;
    }
    await this.database.withContext((client) => client.query('SELECT app.set_product_abc_settings($1, $2::jsonb)', [branch, JSON.stringify(data)]));
    return { ok: true };
  }

  /** Subcategorias com as faixas próprias na filial. */
  @Get('category-rules')
  rules(@Query('branch') branch: string | undefined) {
    const branchId = requireUuid(branch);
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.product_abc_category_rules($1)', [branchId])).rows,
    );
  }

  @Put('category-rules/:branchId/:categoryId')
  @HttpCode(200)
  async saveRule(@Param('branchId') branchId: string, @Param('categoryId') categoryId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const category = requireUuid(categoryId);
    const data = mins(asBody(rawBody));
    await this.database.withContext((client) =>
      client.query('SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [branch, category, JSON.stringify(data)]));
    return { ok: true };
  }

  /** Tira a exceção: a subcategoria volta a usar as faixas da filial. */
  @Delete('category-rules/:branchId/:categoryId')
  @HttpCode(200)
  async removeRule(@Param('branchId') branchId: string, @Param('categoryId') categoryId: string) {
    const branch = requireUuid(branchId);
    const category = requireUuid(categoryId);
    await this.database.withContext((client) => client.query('SELECT app.set_product_abc_category_rule($1, $2, NULL)', [branch, category]));
    return { ok: true };
  }

  @Post('recalculate/:branchId')
  @HttpCode(200)
  async recalculate(@Param('branchId') branchId: string) {
    const branch = requireUuid(branchId);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.product_abc_recalculate_now($1) AS r', [branch])).rows[0].r,
    );
  }

  /**
   * Calculadora: refaz a curva da filial com as vendas reais e parâmetros de teste (período, data
   * final, faixas e expediente). Nada é gravado; o banco confere quem configura a filial.
   */
  @Post('simulate/:branchId')
  @HttpCode(200)
  async simulate(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const body = asBody(rawBody);
    const data: Record<string, unknown> = { ...mins(body), ...windowData(body) };
    const search = body.search;
    if (search !== undefined && search !== null && (typeof search !== 'string' || search.length > 100)) throw new AppError('FA005');
    if (body.onlyChanged !== undefined && typeof body.onlyChanged !== 'boolean') throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.product_abc_simulate($1, $2::jsonb, $3, $4) AS r', [
          branch, JSON.stringify(data), typeof search === 'string' ? search.trim() || null : null, body.onlyChanged === true,
        ])).rows[0].r,
    );
  }

  /**
   * Calculadora, média mensal: a média de cada produto com tudo o que vendeu, sem as vendas atípicas
   * e sem os dias sem estoque. Nada é gravado.
   */
  @Post('average/:branchId')
  @HttpCode(200)
  async average(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const body = asBody(rawBody);
    const data = { ...windowData(body), ...cutData(body) };
    const search = body.search;
    if (search !== undefined && search !== null && (typeof search !== 'string' || search.length > 100)) throw new AppError('FA005');
    if (body.onlyAffected !== undefined && typeof body.onlyAffected !== 'boolean') throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.product_average_simulate($1, $2::jsonb, $3, $4) AS r', [
          branch, JSON.stringify(data), typeof search === 'string' ? search.trim() || null : null, body.onlyAffected === true,
        ])).rows[0].r,
    );
  }

  /** O que saiu da conta de um produto: as vendas atípicas e os trechos sem estoque. */
  @Post('average/:branchId/:productId')
  @HttpCode(200)
  async averageDetail(@Param('branchId') branchId: string, @Param('productId') productId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const product = requireUuid(productId);
    const body = asBody(rawBody);
    const data = { ...windowData(body), ...cutData(body) };
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.product_average_detail($1, $2, $3::jsonb) AS r', [branch, product, JSON.stringify(data)])).rows[0].r,
    );
  }

  /**
   * Calculadora de estoque, fase 3: mínimo e máximo de cada produto pela média limpa e pelos dias de
   * cobertura da subcategoria na curva dele. Nada é gravado.
   */
  @Post('minmax/:branchId')
  @HttpCode(200)
  async minmax(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const body = asBody(rawBody);
    const data = { ...windowData(body), ...cutData(body) };
    const { search, status } = body;
    if (search !== undefined && search !== null && (typeof search !== 'string' || search.length > 100)) throw new AppError('FA005');
    if (status !== undefined && status !== null && status !== '' && (typeof status !== 'string' || !STATUSES.includes(status))) throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.stock_minmax_simulate($1, $2::jsonb, $3, $4) AS r', [
          branch, JSON.stringify(data), typeof search === 'string' ? search.trim() || null : null, typeof status === 'string' && status !== '' ? status : null,
        ])).rows[0].r,
    );
  }

  /** Corte das vendas atípicas, rotina e contagem do mínimo e máximo gravados na filial. */
  @Get('minmax-settings/:branchId')
  minmaxSettings(@Param('branchId') branchId: string) {
    const branch = requireUuid(branchId);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.stock_minmax_settings($1) AS r', [branch])).rows[0].r,
    );
  }

  /** Troca o corte das vendas atípicas da gravação e liga ou desliga a rotina do mínimo e máximo. */
  @Put('minmax-settings/:branchId')
  @HttpCode(200)
  async saveMinmaxSettings(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const body = asBody(rawBody);
    const cut = cutData(body);
    if (cut.sensitivity === undefined || cut.floor === undefined || cut.minSales === undefined || typeof body.autoEnabled !== 'boolean') throw new AppError('FA253');
    const data = { ...cut, autoEnabled: body.autoEnabled };
    await this.database.withContext((client) => client.query('SELECT app.set_stock_minmax_settings($1, $2::jsonb)', [branch, JSON.stringify(data)]));
    return { ok: true };
  }

  /** O que a gravação do mínimo e máximo mudaria agora na filial. Nada é gravado. */
  @Post('minmax-preview/:branchId')
  @HttpCode(200)
  minmaxPreview(@Param('branchId') branchId: string) {
    const branch = requireUuid(branchId);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.stock_minmax_preview($1) AS r', [branch])).rows[0].r,
    );
  }

  /** Grava o mínimo e o máximo de agora nos produtos da filial (os travados ficam como estão). */
  @Post('minmax-save/:branchId')
  @HttpCode(200)
  minmaxSave(@Param('branchId') branchId: string) {
    const branch = requireUuid(branchId);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.stock_minmax_save($1) AS r', [branch])).rows[0].r,
    );
  }

  /** Mínimo e máximo do produto em cada filial, com o estoque e as últimas mudanças. */
  @Get('stock-levels/:productId')
  stockLevels(@Param('productId') productId: string) {
    const product = requireUuid(productId);
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.product_stock_levels($1)', [product])).rows,
    );
  }

  /** Trava o mínimo e o máximo do produto na filial ({minimum, maximum}) ou, com lock nulo, destrava. */
  @Put('stock-levels/:branchId/:productId')
  @HttpCode(200)
  async lockStockLevel(@Param('branchId') branchId: string, @Param('productId') productId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const product = requireUuid(productId);
    const body = asBody(rawBody);
    let data: Record<string, number> | null = null;
    if (body.lock !== undefined && body.lock !== null) {
      const lock = asBody(body.lock);
      const { minimum, maximum } = lock;
      if (typeof minimum !== 'number' || typeof maximum !== 'number' || !Number.isInteger(minimum) || !Number.isInteger(maximum)
          || minimum < 0 || maximum > 9999999) throw new AppError('FA255');
      data = { minimum, maximum };
    }
    await this.database.withContext((client) =>
      client.query('SELECT app.set_product_stock_lock($1, $2, $3::jsonb)', [branch, product, data === null ? null : JSON.stringify(data)]));
    return { ok: true };
  }

  /** Produtos ativos da filial com mínimo, máximo, faceamento e financiamento (até 500, por nome). */
  @Get('stock-shelf/:branchId')
  stockShelf(@Param('branchId') branchId: string, @Query('q') q: string | undefined, @Query('category') category: string | undefined, @Query('filled') filled: string | undefined) {
    const branch = requireUuid(branchId);
    const filters = {
      q: typeof q === 'string' ? q.slice(0, 100) : null,
      category: category ? requireUuid(category) : null,
      filled: filled === '1',
    };
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.stock_shelf_products($1, $2::jsonb) AS r', [branch, JSON.stringify(filters)])).rows[0].r,
    );
  }

  /**
   * Grava o faceamento e o financiamento de até 500 produtos da filial, tudo ou nada: [{productId, financing, facing,
   * financingUntil?, facingUntil?}]. Sem a chave da validade, fica a gravada; nula, não vence.
   */
  @Put('stock-shelf/:branchId')
  @HttpCode(200)
  async saveStockShelf(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const { items } = asBody(rawBody);
    if (!Array.isArray(items) || items.length === 0 || items.length > 500) throw new AppError('FA412');
    const amount = (value: unknown) => {
      if (typeof value !== 'number' || !Number.isInteger(value) || value < 0 || value > 9999999) throw new AppError('FA412');
      return value;
    };
    const until = (item: Record<string, unknown>, key: string) => {
      const value = item[key];
      if (value === undefined) return {};
      if (value !== null && (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value))) throw new AppError('FA412');
      return { [key]: value };
    };
    const data = items.map((raw) => {
      const item = asBody(raw);
      return { productId: requireUuid(item.productId), financing: amount(item.financing), facing: amount(item.facing), ...until(item, 'financingUntil'), ...until(item, 'facingUntil') };
    });
    return this.database.withContext(async (client) => ({
      changed: (await client.query<{ n: number }>('SELECT app.set_stock_shelf($1, $2::jsonb) AS n', [branch, JSON.stringify(data)])).rows[0].n,
    }));
  }

  /** Tudo o que mudou no estoque do produto (curva, mínimo, máximo, média, faceamento e financiamento), por páginas. */
  @Get('stock-audit/:productId')
  stockAudit(@Param('productId') id: string, @Query('branch') branch?: string, @Query('type') type?: string, @Query('page') page?: string) {
    const productId = requireUuid(id);
    const branchId = branch === undefined || branch === '' ? null : requireUuid(branch);
    if (type !== undefined && type !== '' && !AUDIT_TYPES.includes(type)) throw new AppError('FA005');
    if (page !== undefined && !/^[1-9]\d{0,5}$/.test(page)) throw new AppError('FA005');
    const offset = (Number(page ?? 1) - 1) * AUDIT_PER_PAGE;
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: Record<string, unknown> }>(
        'SELECT app.product_stock_audit($1, $2, $3, $4, $5) AS r',
        [productId, branchId, type || null, offset, AUDIT_PER_PAGE],
      );
      return { ...rows[0].r, perPage: AUDIT_PER_PAGE };
    });
  }

  /** Subcategorias com os dias de cobertura da rede e os da filial. */
  @Get('coverage/:branchId')
  coverage(@Param('branchId') branchId: string) {
    const branch = requireUuid(branchId);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.stock_coverage_rules($1) AS r', [branch])).rows[0].r,
    );
  }

  /** Preenche com o padrão (ou com os dias informados) as subcategorias da rede que ainda não têm dias. */
  @Post('coverage/fill')
  @HttpCode(200)
  async fillCoverage(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const days = body.days === undefined || body.days === null ? null : coverageDays(body.days);
    return this.database.withContext(
      async (client) => ({
        filled: (await client.query<{ n: number }>('SELECT app.fill_stock_coverage_rules($1::jsonb) AS n', [days === null ? null : JSON.stringify(days)])).rows[0].n,
      }),
    );
  }

  /** Dias padrão da rede: os que toda subcategoria nova recebe. Não muda as que já existem. */
  @Put('coverage-default')
  @HttpCode(200)
  async saveCoverageDefault(@RequestBody() rawBody: unknown) {
    const days = coverageDays(asBody(rawBody).days);
    await this.database.withContext((client) => client.query('SELECT app.set_stock_coverage_default($1::jsonb)', [JSON.stringify(days)]));
    return { ok: true };
  }

  /** Dias de cobertura da subcategoria: da rede (sem filial) ou a exceção da filial. Sem dias, tira o cadastro. */
  @Put('coverage/:categoryId')
  @HttpCode(200)
  async saveCoverage(@Param('categoryId') categoryId: string, @RequestBody() rawBody: unknown) {
    const category = requireUuid(categoryId);
    const body = asBody(rawBody);
    const branch = body.branchId === null || body.branchId === undefined || body.branchId === '' ? null : requireUuid(body.branchId as string);
    const days = body.days === undefined || body.days === null ? null : coverageDays(body.days);
    await this.database.withContext((client) =>
      client.query('SELECT app.set_stock_coverage_rule($1, $2, $3::jsonb)', [branch, category, days === null ? null : JSON.stringify(days)]));
    return { ok: true };
  }

  /** Produtos da curva (A, B, C ou D; sem curva, todas) na filial, com busca por nome, código ou código de barras. */
  @Get('products')
  products(@Query('branch') branch: string | undefined, @Query('curve') curve: string | undefined, @Query('q') search: string | undefined) {
    const branchId = requireUuid(branch);
    if (curve !== undefined && curve !== '' && !['A', 'B', 'C', 'D'].includes(curve)) throw new AppError('FA005');
    if (search !== undefined && search.length > 100) throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query('SELECT * FROM app.product_abc_products($1, $2, $3)', [branchId, curve || null, search?.trim() || null])).rows,
    );
  }

  /** Curva do produto em cada filial, com as últimas mudanças. */
  @Get('products/:id')
  product(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.product_abc_curves($1)', [productId])).rows,
    );
  }

  /** Expediente da filial em cada dia da semana e nos feriados: full, half ou closed. */
  @Put('calendar/:branchId')
  @HttpCode(200)
  async saveCalendar(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const branch = requireUuid(branchId);
    const body = asBody(rawBody);
    const data: Record<string, string> = {};
    for (const field of WEEK) {
      const value = body[field];
      if (typeof value !== 'string' || !MODES.includes(value)) throw new AppError('FA585');
      data[field] = value;
    }
    await this.database.withContext((client) => client.query('SELECT app.set_branch_calendar($1, $2::jsonb)', [branch, JSON.stringify(data)]));
    return { ok: true };
  }

  /** Feriados do ano: os nacionais (já contados) e os cadastrados. */
  @Get('holidays')
  holidays(@Query('year') year: string | undefined) {
    if (year === undefined || !/^\d{4}$/.test(year)) throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query("SELECT id, to_char(holiday_on, 'YYYY-MM-DD') AS holiday_on, name, branch_id, branch_name, is_national, can_manage FROM app.holidays($1)", [Number(year)])).rows,
    );
  }

  /** Feriado de uma filial ou, sem filial, do grupo todo. */
  @Post('holidays')
  @HttpCode(200)
  async addHoliday(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branch = body.branchId === null || body.branchId === undefined || body.branchId === '' ? null : requireUuid(body.branchId as string);
    if (typeof body.day !== 'string' || !DATE.test(body.day) || Number.isNaN(Date.parse(body.day))) throw new AppError('FA585');
    if (typeof body.name !== 'string' || body.name.trim().length < 1 || body.name.trim().length > 80) throw new AppError('FA585');
    const { day, name } = body;
    return this.database.withContext(
      async (client) => ({ id: (await client.query<{ id: string }>('SELECT app.add_holiday($1, $2::date, $3) AS id', [branch, day, name.trim()])).rows[0].id }),
    );
  }

  @Delete('holidays/:id')
  @HttpCode(200)
  async removeHoliday(@Param('id') id: string) {
    const holidayId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.remove_holiday($1)', [holidayId]));
    return { ok: true };
  }
}
