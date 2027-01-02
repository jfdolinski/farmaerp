import { Body as RequestBody, Controller, Get, HttpCode, Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy, Post, Query, UseGuards } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/** Os dados do painel se atualizam a cada 15 minutos. */
const TICK_MS = 15 * 60 * 1000;
const DAY = /^\d{4}-\d{2}-\d{2}$/;

/** Rotina que atualiza as views materializadas do painel (a primeira logo depois de subir). */
@Injectable()
export class DashboardRefreshService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private first: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.DASHBOARD_WORKER === 'off') return;
    this.first = setTimeout(() => void this.routines.track('dashboard', () => this.tick()), 30_000);
    this.first.unref();
    this.timer = setInterval(() => void this.routines.track('dashboard', () => this.tick()), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
    if (this.first) clearTimeout(this.first);
  }

  /** Uma atualização. Nunca lança. */
  async tick(): Promise<boolean> {
    if (this.running) return false;
    this.running = true;
    try {
      await runWithContext({ traceId: uuidv7() }, () =>
        this.database.withContext((client) => client.query('SELECT app.refresh_dashboard()'), { worker: 'dashboard' }),
      );
      // Com os dados em dia: filial vendendo abaixo do normal para o horário ganha um alerta (e o aviso no celular).
      await runWithContext({ traceId: uuidv7() }, () =>
        this.database.withContext((client) => client.query('SELECT app.check_sales_alerts()'), { worker: 'dashboard' }),
      );
      return true;
    } catch (error) {
      this.logger.pino.error({ context: 'DashboardRefreshService', err: error }, 'falha ao atualizar o painel');
      failRoutine(error);
      return false;
    } finally {
      this.running = false;
    }
  }
}

const optionalUuid = (value?: string) => (value ? requireUuid(value) : undefined);

/** Com o que o painel compara: período anterior, mesmo dia da semana, mesmo dia útil do mês, mesmo dia do mês ou ano passado. */
const COMPARISONS = ['previous', 'weekday', 'business_day', 'month_day', 'year'];

/** Painel da retaguarda: vendas e compras do período, com os filtros e o período anterior. Regras e permissões no banco. */
/** Origem das vendas, compras e devoluções: do sistema ou das notas importadas (vazio: todas). */
function optionalOrigin(value?: string): 'system' | 'import' | undefined {
  if (value === undefined || value === '') return undefined;
  if (value !== 'system' && value !== 'import') throw new AppError('FA005');
  return value;
}

@Controller('admin/dashboard')
@UseGuards(SessionGuard)
export class DashboardController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  dashboard(
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('branch') branch?: string,
    @Query('seller') seller?: string,
    @Query('category') category?: string,
    @Query('manufacturer') manufacturer?: string,
    @Query('product') product?: string,
    @Query('supplier') supplier?: string,
    @Query('method') method?: string,
    @Query('single') single?: string,
    @Query('origin') origin?: string,
    @Query('compare') compare?: string,
    @Query('cut') cut?: string,
    @Query('same_stores') sameStores?: string,
  ) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    if (single !== undefined && single !== '' && single !== '1' && single !== '0') throw new AppError('FA005');
    if (cut !== undefined && cut !== '' && cut !== '1' && cut !== '0') throw new AppError('FA005');
    if (sameStores !== undefined && sameStores !== '' && sameStores !== '1' && sameStores !== '0') throw new AppError('FA005');
    if (compare !== undefined && compare !== '' && !COMPARISONS.includes(compare)) throw new AppError('FA005');
    if ((manufacturer && !/^[co]:.{1,200}$/.test(manufacturer)) || (method && !/^[a-z_]{2,30}$/.test(method))) throw new AppError('FA005');
    const filters = {
      branch: optionalUuid(branch), seller: optionalUuid(seller), category: optionalUuid(category), product: optionalUuid(product),
      supplier: optionalUuid(supplier), manufacturer: manufacturer || undefined, method: method || undefined,
      // Só as vendas de um item (um produto, em qualquer quantidade).
      single: single === '1',
      origin: optionalOrigin(origin),
      // Com o que comparar (vazio: o período imediatamente anterior) e o corte "até a mesma hora".
      compare: compare || undefined,
      cut: cut === '1',
      // Mesmas lojas: sem as filiais que ainda não vendiam no começo da comparação.
      same_stores: sameStores === '1',
    };
    return this.database.withContext(async (client) => {
      const data = (await client.query<{ x: { tables?: { sellers?: { key: string | null; current: number }[] } } }>(
        'SELECT app.dashboard($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)],
      )).rows[0].x;
      // A meta de cada vendedor no período (proporcional aos dias de cada mês) e quanto dela foi atingido.
      const goals = (await client.query<{ x: Record<string, number> }>(
        'SELECT app.dashboard_seller_goals($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify({ branch: filters.branch })],
      )).rows[0].x;
      for (const row of data.tables?.sellers ?? []) {
        const goal = row.key ? goals[row.key] ?? null : null;
        Object.assign(row, { goal, goal_pct: goal ? Math.round((10000 * row.current) / goal) / 100 : null });
      }
      return data;
    });
  }

  /** Aba Estoque: estoque de agora (ou a foto do fim do período), comparado com a foto do fim do período anterior. */
  @Get('stock')
  stock(
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('branch') branch?: string,
    @Query('category') category?: string,
    @Query('manufacturer') manufacturer?: string,
    @Query('product') product?: string,
  ) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    if (manufacturer && !/^[co]:.{1,200}$/.test(manufacturer)) throw new AppError('FA005');
    const filters = {
      branch: optionalUuid(branch), category: optionalUuid(category), product: optionalUuid(product), manufacturer: manufacturer || undefined,
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_stock($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Aba Financeiro: a pagar (com as baixas), crediário a receber e cashback. */
  @Get('finance')
  finance(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string, @Query('supplier') supplier?: string) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    const filters = { branch: optionalUuid(branch), supplier: optionalUuid(supplier) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_finance($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Aba Clientes: identificados, novos, recorrentes, sumidos, curva ABC e os maiores clientes. */
  @Get('customers')
  customers(
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('branch') branch?: string,
    @Query('seller') seller?: string,
    @Query('origin') origin?: string,
  ) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller), origin: optionalOrigin(origin) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_customers($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Metas do mês (aaaa-mm) e o atingido, por filial e vendedor. */
  @Get('goals')
  goals(@Query('month') month?: string, @Query('branch') branch?: string, @Query('seller') seller?: string) {
    if (!month || !/^\d{4}-(0[1-9]|1[0-2])$/.test(month)) throw new AppError('FA005');
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_goals($1::date, $2::jsonb) AS x', [`${month}-01`, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Os sete indicadores do cadastro de metas no mês: meta, realizado, projeção e situação. */
  @Get('goal-indicators')
  goalIndicators(@Query('month') month?: string, @Query('branch') branch?: string, @Query('seller') seller?: string) {
    if (!month || !/^\d{4}-(0[1-9]|1[0-2])$/.test(month)) throw new AppError('FA005');
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_goal_indicators($1::date, $2::jsonb) AS x', [`${month}-01`, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Lança, muda ou tira (amount vazio) a meta do mês da filial ou de um vendedor. */
  @Post('goals')
  @HttpCode(200)
  async setGoal(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branchId);
    if (typeof body.month !== 'string' || !/^\d{4}-(0[1-9]|1[0-2])$/.test(body.month)) throw new AppError('FA661');
    const sellerId = body.sellerId === undefined || body.sellerId === null || body.sellerId === '' ? null : requireUuid(body.sellerId);
    let amount: number | null = null;
    if (body.amount !== undefined && body.amount !== null && body.amount !== '') {
      amount = typeof body.amount === 'number' ? body.amount : typeof body.amount === 'string' && /^\d{1,9}(\.\d{1,2})?$/.test(body.amount) ? Number(body.amount) : Number.NaN;
      if (!Number.isFinite(amount)) throw new AppError('FA661');
    }
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string | null }>('SELECT app.set_sales_goal($1, $2::date, $3, $4) AS id', [branchId, `${body.month as string}-01`, sellerId, amount]);
      return { id: rows[0].id };
    });
  }

  /** Normal esperado (cada dia contra a mediana do mesmo dia da semana) e recordes das filiais. */
  @Get('insights')
  insights(
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('branch') branch?: string,
    @Query('seller') seller?: string,
    @Query('category') category?: string,
    @Query('manufacturer') manufacturer?: string,
    @Query('product') product?: string,
    @Query('method') method?: string,
    @Query('single') single?: string,
    @Query('origin') origin?: string,
  ) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    if (single !== undefined && single !== '' && single !== '1' && single !== '0') throw new AppError('FA005');
    if ((manufacturer && !/^[co]:.{1,200}$/.test(manufacturer)) || (method && !/^[a-z_]{2,30}$/.test(method))) throw new AppError('FA005');
    const filters = {
      branch: optionalUuid(branch), seller: optionalUuid(seller), category: optionalUuid(category), product: optionalUuid(product),
      manufacturer: manufacturer || undefined, method: method || undefined, single: single === '1', origin: optionalOrigin(origin),
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_insights($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Calendário da farmácia: os dias do mês e os dias úteis que costumam vender mais ou menos. */
  @Get('calendar')
  calendar(@Query('branch') branch?: string, @Query('seller') seller?: string, @Query('origin') origin?: string) {
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller), origin: optionalOrigin(origin) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_calendar($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Clima de cada dia do período nas filiais do filtro (INMET) e as filiais sem clima. */
  @Get('weather')
  weather(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    const filters = { branch: optionalUuid(branch) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_weather($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Clima e vendas: quanto a venda muda em dia de chuva, de frio e de calor, no total e por grupo de categoria. */
  @Get('weather-sales')
  weatherSales(@Query('branch') branch?: string, @Query('origin') origin?: string) {
    const filters = { branch: optionalUuid(branch), origin: optionalOrigin(origin) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_weather_sales($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Ritmo do dia (hoje sobre a faixa dos dias iguais) e projeção de fechamento do dia e do mês. */
  @Get('pace')
  pace(@Query('branch') branch?: string, @Query('seller') seller?: string, @Query('origin') origin?: string) {
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller), origin: optionalOrigin(origin) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_pace($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Movimento da loja: o que os celulares com o Suri Contador contaram, cruzado com as vendas do mesmo tempo. */
  @Get('counter')
  counter(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    const filters = { branch: optionalUuid(branch) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_counter($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Mapa de horários: faturamento e vendas por dia da semana e hora. */
  @Get('hours')
  hours(
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('branch') branch?: string,
    @Query('seller') seller?: string,
    @Query('origin') origin?: string,
  ) {
    if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
      throw new AppError('FA005');
    }
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller), origin: optionalOrigin(origin) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.dashboard_hours($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x,
    );
  }
}

/** Alertas de vendas abaixo do normal (últimos 7 dias) nas filiais em que a pessoa vê as vendas: app da equipe e painel. */
@Controller('sales-alerts')
@UseGuards(SessionGuard)
export class SalesAlertsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get('mine')
  mine() {
    return this.database.withContext(async (client) => (await client.query<{ x: unknown }>('SELECT app.my_sales_alerts() AS x')).rows[0].x);
  }
}
