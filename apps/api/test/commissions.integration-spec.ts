// Comissões contra o banco real: as rotas devolvem o resumo e o extrato, respeitam quem pode ver e
// recusam período e filtro inválidos. O cálculo é testado no banco (db/tests/commission.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const NOBODY = '019a0000-0000-7000-8000-00000000ffff';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('comissões contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const users = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const get = (path: string, email = ADMIN) =>
    request(app.getHttpServer()).get(path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const range = 'from=2026-11-01&to=2026-11-30';

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      const body = (await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: PASSWORD }).expect(200)).body as Json;
      sessions.set(email, body.token as string);
      users.set(email, ((await get('/auth/me', email).expect(200)).body as Json).userId as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('sem sessão, responde 401', async () => {
    await request(app.getHttpServer()).get(`/admin/commissions?${range}`).set('X-Forwarded-For', ip()).expect(401);
  });

  it('o resumo devolve o período, os vendedores e o total; quem não tem a permissão vê só o seu', async () => {
    const all = (await get(`/admin/commissions?${range}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(all).toMatchObject({
      from: '2026-11-01', to: '2026-11-30', view_all: true, sellers: expect.any(Array),
      total: { sold: expect.any(Number), returned: expect.any(Number), commission: expect.any(Number) },
    });
    const own = (await get(`/admin/commissions?${range}`, OPERATOR).expect(200)).body as Json;
    expect(own.view_all).toBe(false);
    for (const row of own.sellers as Json[]) expect(row.seller_id).toBe(users.get(OPERATOR));
  });

  it('o extrato é do vendedor pedido; sem a permissão, só o próprio', async () => {
    const admin = users.get(ADMIN)!;
    const operator = users.get(OPERATOR)!;
    const mine = (await get(`/admin/commissions/${operator}?${range}`, OPERATOR).expect(200)).body as Json;
    expect(mine).toMatchObject({ seller: { id: operator }, entries: expect.any(Array), truncated: false, total: { entries: expect.any(Number) } });
    expect(((await get(`/admin/commissions/${operator}?${range}`).expect(200)).body as Json).seller.id).toBe(operator);
    expect(codeOf(await get(`/admin/commissions/${admin}?${range}`, OPERATOR).expect(404))).toBe('FA006');
    expect(codeOf(await get(`/admin/commissions/${NOBODY}?${range}`).expect(404))).toBe('FA006');
  });

  it.each([
    ['sem período', '/admin/commissions'],
    ['data fora do formato', '/admin/commissions?from=01/11/2026&to=2026-11-30'],
    ['fim antes do começo', '/admin/commissions?from=2026-11-30&to=2026-11-01'],
    ['mais de um ano', '/admin/commissions?from=2024-01-01&to=2026-11-30'],
    ['filial fora do formato', `/admin/commissions?${range}&branch=centro`],
    ['vendedor fora do formato', `/admin/commissions/abc?${range}`],
  ])('recusa %s com FA005', async (_label, path) => {
    expect(codeOf(await get(path).expect(422))).toBe('FA005');
  });
});
