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
    expect(Object.keys(body.tables).sort()).toEqual(['branches', 'categories', 'manufacturers', 'payments', 'products', 'sellers', 'suppliers']);
  });

  it('aba Estoque: cards, tabelas e a foto do dia; filtros inválidos recusados', async () => {
    expect(await app.get(DashboardRefreshService).tick()).toBe(true);
    const body = (await get(`/admin/dashboard/stock?from=2026-11-01&to=2026-11-30&branch=${CENTRO}`).expect(200)).body as Json;
    expect(body).toMatchObject({
      period: { from: '2026-11-01', to: '2026-11-30' }, previous: { from: '2026-10-02', to: '2026-10-31' }, can_cost: true,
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

  it('sem sessão, 401; período ou filtro inválido, recusado', async () => {
    await get('/admin/dashboard?from=2026-11-01&to=2026-11-30', false).expect(401);
    expect(((await get('/admin/dashboard?from=ontem&to=2026-11-30').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-30&to=2026-11-01').expect(422)).body as Json).code).toBe('FA620');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&product=x').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&manufacturer=qualquer').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get('/admin/dashboard?from=2026-11-01&to=2026-11-30&single=talvez').expect(422)).body as Json).code).toBe('FA005');
  });
});
