// Contagem por amostra pela API contra o banco real. As regras são testadas no banco
// (db/tests/sample-count.test.mjs); aqui, as rotas, a permissão, a senha do ajuste e os códigos.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const TABLETS = '019a0000-0000-7000-8000-000000000022';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('contagem por amostra contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const as = (email: string, method: 'get' | 'post' | 'put', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('agenda, conta no app e resolve a diferença com a senha', async () => {
    await request(server()).get('/admin/sample-counts').expect(401);
    await request(server()).get('/staff-app/sample-counts').expect(401);
    const panel = (await as(MANAGER, 'get', '/admin/sample-counts').expect(200)).body as Json;
    const branch = (panel.options.branches as Json[]).find((b) => b.id === CENTRO) as Json;
    expect((panel.options.categories as Json[]).map((c) => c.id)).toContain(TABLETS);
    // O operador não agenda nem conta: não vê filial nenhuma.
    expect(((await as(OPERATOR, 'get', '/admin/sample-counts').expect(200)).body as Json).options.branches).toEqual([]);

    const me = ((await as(MANAGER, 'get', '/auth/me').expect(200)).body as Json);
    const assigneeId = (me.userId ?? me.id) as string;
    expect((branch.counters as Json[]).map((c) => c.id)).toContain(assigneeId);
    const body = {
      branchId: CENTRO, name: 'Comprimidos', assigneeId, frequency: 'once', startOn: today,
      rules: { subcategories: [{ categoryId: TABLETS, quantity: 2 }] },
    };
    expect(codeOf(await as(OPERATOR, 'post', '/admin/sample-counts/schedules').send(body).expect(403))).toBe('FA002');
    expect(codeOf(await as(MANAGER, 'post', '/admin/sample-counts/schedules').send({ ...body, rules: {} }).expect(422))).toBe('FA573');
    expect(codeOf(await as(MANAGER, 'post', '/admin/sample-counts/schedules').send({ ...body, startOn: '01/01/2030' }).expect(422))).toBe('FA005');
    const scheduleId = ((await as(MANAGER, 'post', '/admin/sample-counts/schedules').send(body).expect(200)).body as Json).id as string;
    await as(MANAGER, 'put', `/admin/sample-counts/schedules/${scheduleId}`).send({ ...body, name: 'Comprimidos da semana' }).expect(200);
    expect(codeOf(await as(MANAGER, 'post', `/admin/sample-counts/schedules/${scheduleId}/active`).send({ active: 'sim' }).expect(422))).toBe('FA005');

    // Abrir o app gera a contagem do dia; a lista vem sem o saldo.
    const mine = (await as(MANAGER, 'get', '/staff-app/sample-counts').expect(200)).body as Json;
    const count = (mine.counts as Json[]).find((c) => c.name === 'Comprimidos da semana') as Json;
    expect(count.items).toHaveLength(2);
    expect(JSON.stringify(mine)).not.toMatch(/systemQuantity/);
    expect(((await as(OPERATOR, 'get', '/staff-app/sample-counts').expect(200)).body as Json).counts).toEqual([]);
    expect(codeOf(await as(MANAGER, 'post', `/admin/sample-counts/schedules/${scheduleId}/generate`).expect(422))).toBe('FA575');

    const [first, second] = count.items as Json[];
    const put = (id: string, quantity: unknown, email = MANAGER) => as(email, 'post', `/staff-app/sample-counts/items/${id}`).send({ quantity });
    expect(codeOf(await put(first.id, '3').expect(422))).toBe('FA577');
    expect(codeOf(await put(first.id, -1).expect(422))).toBe('FA577');
    expect(codeOf(await put(first.id, 1, ADMIN).expect(404))).toBe('FA006');
    expect((await put(first.id, 100000).expect(200)).body).toEqual({ pending: 1, done: false });
    // O segundo fica igual ao sistema: conta qualquer coisa, vê o saldo na retaguarda e corrige.
    await put(second.id, 0).expect(200);
    let detail = (await as(MANAGER, 'get', `/admin/sample-counts/${count.id}`).expect(200)).body as Json;
    const system = (detail.items as Json[]).find((i) => i.id === second.id)!.systemQuantity as number;
    expect((await put(second.id, system).expect(200)).body).toEqual({ pending: 0, done: true });

    detail = (await as(MANAGER, 'get', `/admin/sample-counts/${count.id}`).expect(200)).body as Json;
    expect(detail).toMatchObject({ status: 'counted', canAdjust: true });
    const wrong = (detail.items as Json[])[0];
    expect(wrong).toMatchObject({ id: first.id, countedQuantity: 100000, reasons: [{ code: 'subcategory', detail: 'Comprimidos' }] });
    const resolve = (payload: Json, email = MANAGER) => as(email, 'post', `/admin/sample-counts/${count.id}/resolve`).send(payload);
    expect(codeOf(await as(MANAGER, 'post', `/admin/sample-counts/${count.id}/close`).expect(422))).toBe('FA580');
    expect(codeOf(await resolve({ action: 'adjust', itemIds: [first.id] }).expect(422))).toBe('FA005');
    expect(codeOf(await resolve({ action: 'adjust', itemIds: [first.id], password: 'errada' }).expect(422))).toBe('FA409');
    expect(codeOf(await resolve({ action: 'outra', itemIds: [first.id] }).expect(422))).toBe('FA005');
    expect(codeOf(await resolve({ action: 'keep', itemIds: [] }).expect(422))).toBe('FA005');
    // O operador não resolve diferença.
    expect(codeOf(await resolve({ action: 'adjust', itemIds: [first.id], password: PASSWORD }, OPERATOR).expect(403))).toBe('FA002');
    if (wrong.byBatch) {
      expect(codeOf(await resolve({ action: 'adjust', itemIds: [first.id], password: PASSWORD }).expect(422))).toBe('FA579');
      expect((await resolve({ action: 'keep', itemIds: [first.id] }).expect(200)).body).toEqual({ resolved: 1 });
    } else {
      expect((await resolve({ action: 'adjust', itemIds: [first.id], password: PASSWORD }).expect(200)).body).toEqual({ resolved: 1 });
    }
    await as(MANAGER, 'post', `/admin/sample-counts/${count.id}/close`).expect(200);

    const after = (await as(MANAGER, 'get', `/admin/sample-counts?branch=${CENTRO}&from=${today}&to=${today}`).expect(200)).body as Json;
    expect((after.counts as Json[]).find((c) => c.id === count.id)).toMatchObject({ status: 'closed', items: 2, counted: 2, matched: 1 });
    expect(after.accuracy).toMatchObject({ counted: 2, matched: 1 });
    expect(codeOf(await as(MANAGER, 'get', '/admin/sample-counts?from=ontem').expect(422))).toBe('FA005');
    expect(codeOf(await as(MANAGER, 'get', '/admin/sample-counts/x').expect(422))).toBe('FA005');
  });
});
