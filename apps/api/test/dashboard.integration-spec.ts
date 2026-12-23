// Painel da retaguarda contra o banco real (dados do seed e dos outros testes): a rotina atualiza, a
// rota devolve o período e o anterior, e recusa período e filtro inválidos.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { DashboardRefreshService } from './../src/dashboard/dashboard.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('painel contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const get = (path: string, auth = true) => {
    const call = request(app.getHttpServer()).get(path).set('X-Forwarded-For', ip());
    return auth ? call.set('Authorization', `Bearer ${token}`) : call;
  };

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    token = ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
      .send({ email: ADMIN, password: PASSWORD }).expect(200)).body as Json).token as string;
  });

  afterAll(async () => {
    await app.close();
  });

  it('a rotina atualiza e a rota devolve o período, o anterior, os cards, o dia a dia e as tabelas', async () => {
    expect(await app.get(DashboardRefreshService).tick()).toBe(true);
    const body = (await get(`/admin/dashboard?from=2026-11-01&to=2026-11-30&branch=${CENTRO}`).expect(200)).body as Json;
    expect(body).toMatchObject({
      period: { from: '2026-11-01', to: '2026-11-30' }, previous: { from: '2026-10-02', to: '2026-10-31' },
      can_sales: true, can_purchases: true, can_cost: true, refreshed_at: expect.any(String),
      cards: { revenue: { current: expect.any(Number), previous: expect.any(Number) }, purchases: expect.any(Object) },
    });
    expect(body.daily).toHaveLength(30);
    expect(body.cards.single_item).toMatchObject({ current: expect.any(Number) });
    const single = (await get(`/admin/dashboard?from=2026-11-01&to=2026-11-30&single=1`).expect(200)).body as Json;
    expect(single).toMatchObject({ single: true, single_sales: expect.any(Array) });
    // Origem: do sistema ou das notas importadas; outro valor é recusado (também em clientes e horários).
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&origin=import').expect(200)).body as Json).origin).toBe('import');
    for (const path of ['', '/customers', '/hours']) {
      expect(((await get(`/admin/dashboard${path}?from=2026-11-01&to=2026-11-30&origin=todas`).expect(422)).body as Json).code).toBe('FA005');
      await get(`/admin/dashboard${path}?from=2026-11-01&to=2026-11-30&origin=system`).expect(200);
    }
    // Com o que comparar: sem escolher, o período anterior; novembro de 2026 com o mesmo dia da semana anda 35 dias.
    expect(body.compare).toEqual({ requested: 'previous', mode: 'previous', cut: null, cut_day: null });
    const weekday = (await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&compare=weekday&cut=1').expect(200)).body as Json;
    expect(weekday).toMatchObject({ previous: { from: '2026-09-27', to: '2026-10-26' }, compare: { requested: 'weekday', mode: 'weekday' }, notes: expect.any(Array) });
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&compare=year').expect(200)).body as Json).previous).toEqual({ from: '2025-11-02', to: '2025-12-01' });
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&compare=business_day').expect(200)).body as Json).compare.mode).toBe('business_day');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&compare=melhor').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&cut=sim').expect(422)).body as Json).code).toBe('FA005');
    // Melhor, pior e dia típico do período e da comparação.
    expect(body.extremes).toMatchObject({ current: { days: expect.any(Number) }, previous: { days: expect.any(Number) } });
    // Ritmo do dia e projeção de fechamento.
    const pace = (await get('/admin/dashboard/pace').expect(200)).body as Json;
    expect(pace).toMatchObject({ today: expect.any(String), now: expect.stringMatching(/^\d\d:\d\d$/), samples: expect.any(Number), so_far: expect.any(Number) });
    expect(pace.hours).toHaveLength(24);
    expect(pace.month).toMatchObject({ projection: expect.any(Number), days_left: expect.any(Number) });
    expect(((await get('/admin/dashboard/pace?origin=todas').expect(422)).body as Json).code).toBe('FA005');
    // Por que mudou e mesmas lojas.
    expect(body).toHaveProperty('drivers');
    expect(body.same_stores).toEqual({ on: false, excluded: [] });
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&same_stores=1').expect(200)).body as Json).same_stores.on).toBe(true);
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&same_stores=sim').expect(422)).body as Json).code).toBe('FA005');
    // Normal esperado e recordes.
    const insights = (await get('/admin/dashboard/insights?from=2026-11-01&to=2026-11-30').expect(200)).body as Json;
    expect(insights.normal).toMatchObject({ days: expect.any(Number), revenue: expect.any(Object), sales: expect.any(Object), avg_ticket: expect.any(Object) });
    expect(insights.normal.daily).toHaveLength(30);
    expect(insights.records).toMatchObject({ today: expect.any(Number), this_week: expect.any(Number) });
    expect(((await get('/admin/dashboard/insights?from=2026-11-30&to=2026-11-01').expect(422)).body as Json).code).toBe('FA620');
    expect(((await get('/admin/dashboard/insights?from=2026-11-01').expect(422)).body as Json).code).toBe('FA005');
    // Mesmo dia do mês, calendário da farmácia e alertas de vendas abaixo do normal (a rotina do painel verifica a cada atualização).
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&compare=month_day').expect(200)).body as Json).previous).toEqual({ from: '2026-10-01', to: '2026-10-30' });
    const calendar = (await get('/admin/dashboard/calendar').expect(200)).body as Json;
    expect(calendar.days).toHaveLength(31);
    expect(calendar).toMatchObject({ from: expect.any(String), to: expect.any(String), business_days: expect.any(Array) });
    expect(((await get('/admin/dashboard/calendar?branch=x').expect(422)).body as Json).code).toBe('FA005');
    expect((await get('/sales-alerts/mine').expect(200)).body).toMatchObject({ today: expect.any(String), alerts: expect.any(Array) });
    expect(Object.keys(body.tables).sort()).toEqual(['branches', 'categories', 'manufacturers', 'payments', 'products', 'sellers', 'suppliers']);
    // Cada vendedor vem com a meta do período (vazia sem meta) e o % atingido.
    for (const row of body.tables.sellers as Json[]) expect(row).toHaveProperty('goal');
    for (const row of body.tables.sellers as Json[]) expect(row).toHaveProperty('goal_pct');
  });

  it('aba Estoque: cards, tabelas e a foto do dia; filtros inválidos recusados', async () => {
    expect(await app.get(DashboardRefreshService).tick()).toBe(true);
    // Os cards do estoque são a foto de hoje: o período precisa chegar até hoje (fixo em novembro, o teste
    // quebrou na virada para dezembro).
    const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
    const from = `${today.slice(0, 7)}-01`;
    const body = (await get(`/admin/dashboard/stock?from=${from}&to=${today}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(body).toMatchObject({
      period: { from, to: today }, can_cost: true,
      cards: { price_value: { current: expect.any(Number) }, products_with_stock: { current: expect.any(Number) }, expiring: expect.any(Object) },
    });
    expect(Object.keys(body.tables).sort()).toEqual(['branches', 'categories', 'expiring', 'manufacturers', 'rupture', 'stopped', 'stopped_bands']);
    await get('/admin/dashboard/stock?from=2026-11-01&to=2026-11-30', false).expect(401);
    expect(((await get('/admin/dashboard/stock?from=ontem&to=2026-11-30').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard/stock?from=2026-11-30&to=2026-11-01').expect(422)).body as Json).code).toBe('FA620');
    expect(((await get('/admin/dashboard/stock?from=2026-11-01&to=2026-11-30&category=x').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard/stock?from=2026-11-01&to=2026-11-30&manufacturer=qualquer').expect(422)).body as Json).code).toBe('FA005');
  });

  it('aba Clientes: cards, curva ABC e tabelas; filtros inválidos recusados', async () => {
    expect(await app.get(DashboardRefreshService).tick()).toBe(true);
    const body = (await get(`/admin/dashboard/customers?from=2026-11-01&to=2026-11-30&branch=${CENTRO}`).expect(200)).body as Json;
    expect(body).toMatchObject({
      period: { from: '2026-11-01', to: '2026-11-30' }, previous: { from: '2026-10-02', to: '2026-10-31' },
      cards: { active: { current: expect.any(Number) }, new: expect.any(Object), lost: expect.any(Object), identified_pct: expect.any(Object) },
      curves: expect.any(Array),
    });
    expect(Object.keys(body.tables).sort()).toEqual(['lost', 'top']);
    await get('/admin/dashboard/customers?from=2026-11-01&to=2026-11-30', false).expect(401);
    expect(((await get('/admin/dashboard/customers?from=ontem&to=2026-11-30').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard/customers?from=2026-11-01&to=2026-11-30&seller=x').expect(422)).body as Json).code).toBe('FA005');
  });

  it('metas e horários: lança a meta da filial, o painel mostra o atingido; mapa por hora', async () => {
    expect(await app.get(DashboardRefreshService).tick()).toBe(true);
    const month = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date()).slice(0, 7);
    const post = (body: Json) => request(app.getHttpServer()).post('/admin/dashboard/goals').set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${token}`).send(body);
    expect(((await post({ branchId: CENTRO, month, amount: 'muito' }).expect(422)).body as Json).code).toBe('FA661');
    expect(((await post({ branchId: CENTRO, month: '2026-13', amount: 10 }).expect(422)).body as Json).code).toBe('FA661');
    expect(((await post({ branchId: CENTRO, month, amount: '15000.50' }).expect(200)).body as Json).id).toEqual(expect.any(String));
    const goals = (await get(`/admin/dashboard/goals?month=${month}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(goals).toMatchObject({ month: `${month}-01`, total: { goal: 15000.5, achieved: expect.any(Number) }, branches: [{ goal: 15000.5, can_manage: true }] });
    const indicators = (await get(`/admin/dashboard/goal-indicators?month=${month}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(indicators.rows[0]).toMatchObject({ branch_id: CENTRO, seller_id: null, indicators: { revenue: { goal: 15000.5, achieved: expect.any(Number) }, avg_ticket: expect.any(Object) } });
    expect(((await get('/admin/dashboard/goal-indicators?month=2026-1').expect(422)).body as Json).code).toBe('FA005');
    await get(`/admin/dashboard/goal-indicators?month=${month}`, false).expect(401);
    expect(((await post({ branchId: CENTRO, month, amount: null }).expect(200)).body as Json).id).toBeNull();
    expect(((await get(`/admin/dashboard/goals?month=${month}&branch=${CENTRO}`).expect(200)).body as Json).total.goal).toBeNull();
    expect(((await get('/admin/dashboard/goals?month=2026-1').expect(422)).body as Json).code).toBe('FA005');
    const hours = (await get(`/admin/dashboard/hours?from=2026-11-01&to=2026-11-30&branch=${CENTRO}`).expect(200)).body as Json;
    expect(hours).toMatchObject({ period: { from: '2026-11-01', to: '2026-11-30' }, cells: expect.any(Array), weekdays: expect.any(Object) });
    expect(((await get('/admin/dashboard/hours?from=ontem&to=2026-11-30').expect(422)).body as Json).code).toBe('FA005');
  });

  it('sem sessão, 401; período ou filtro inválido, recusado', async () => {
    await get('/admin/dashboard?from=2026-11-01&to=2026-11-30', false).expect(401);
    expect(((await get('/admin/dashboard?from=ontem&to=2026-11-30').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-30&to=2026-11-01').expect(422)).body as Json).code).toBe('FA620');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&product=x').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&manufacturer=qualquer').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&single=talvez').expect(422)).body as Json).code).toBe('FA005');
  });
});
