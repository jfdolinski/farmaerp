// Cadastro de metas contra o banco real: crescimento, metas do mês e recusa do inválido e de quem não
// tem permissão. O cálculo é testado no banco (db/tests/goal-growth.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { GoalGrowthService } from './../src/goals/goal-growth.service.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
// Mês passado e fixo: não mexe nas metas que os outros testes usam.
const MONTH = '2024-05';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('cadastro de metas contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const sheet = async () => (await call('get', `/admin/goals?month=${MONTH}&branch=${CENTRO}`).expect(200)).body as Json;
  const branchGoals = async () => ((await sheet()).rows as Json[]).find((r) => r.branch_id === CENTRO && r.seller_id === null)!.goals as Json;

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    // Sem percentual, a rotina não cria metas nos outros testes.
    await call('put', '/admin/goals/growth').send({ network: { avg_ticket: null }, branches: { [CENTRO]: { avg_ticket: null } } });
    await app.close();
  });

  it('sem sessão, responde 401; sem a permissão, 403', async () => {
    await request(app.getHttpServer()).get(`/admin/goals?month=${MONTH}`).set('X-Forwarded-For', ip()).expect(401);
    expect(codeOf(await call('get', `/admin/goals?month=${MONTH}`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', '/admin/goals/growth', OPERATOR).send({ network: { avg_ticket: 5 } }).expect(403))).toBe('FA002');
  });

  it('grava o crescimento da rede e da filial', async () => {
    await call('put', '/admin/goals/growth').send({ base: 'previous_month', network: { avg_ticket: 5 }, branches: { [CENTRO]: { avg_ticket: 7.5 } } }).expect(200);
    expect(await sheet()).toMatchObject({
      month: `${MONTH}-01`, base: 'previous_month', can_network: true, can_generate: false,
      growth: { network: { avg_ticket: 5 }, branches: { [CENTRO]: { avg_ticket: 7.5 } } },
    });
    expect(codeOf(await call('put', '/admin/goals/growth').send({ network: { avg_ticket: -100 } }).expect(422))).toBe('FA396');
  });

  it('grava, muda e tira a meta à mão; mês passado não gera', async () => {
    const goal = { branchId: CENTRO, indicator: 'avg_ticket' };
    expect((await call('put', '/admin/goals').send({ month: MONTH, goals: [{ ...goal, amount: 82.5 }] }).expect(200)).body).toEqual({ changed: 1 });
    expect((await branchGoals()).avg_ticket).toMatchObject({ amount: 82.5, automatic: false });
    await call('put', '/admin/goals').send({ month: MONTH, goals: [{ ...goal, amount: null }] }).expect(200);
    expect((await branchGoals()).avg_ticket).toMatchObject({ amount: null, removed: true });
    expect(codeOf(await call('put', '/admin/goals').send({ month: MONTH, goals: [{ ...goal, amount: 0 }] }).expect(422))).toBe('FA661');
    expect(codeOf(await call('post', '/admin/goals/generate').send({ month: MONTH }).expect(422))).toBe('FA661');
  });

  it('mês, lista e filial fora do formato: 422', async () => {
    expect(codeOf(await call('get', '/admin/goals?month=2024-13').expect(422))).toBe('FA005');
    expect(codeOf(await call('put', '/admin/goals').send({ month: MONTH, goals: 'x' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('put', '/admin/goals').send({ month: MONTH, goals: [{ branchId: 'x', indicator: 'revenue', amount: 1 }] }).expect(422))).toBe('FA005');
  });

  it('a rotina roda e devolve os números', async () => {
    expect(await app.get(GoalGrowthService).tick()).toEqual({ groups: expect.any(Number), changed: expect.any(Number) });
  });
});
