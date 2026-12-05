// Recebimento de notas pelo Suri Equipe, pela API contra o banco real. As regras são testadas no
// banco (db/tests/goods-receipt.test.mjs); aqui, as rotas, a permissão e os códigos de erro.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { v7 as uuidv7 } from 'uuid';
import { AppModule } from './../src/app.module.js';

const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** Chave de NF-e (modelo 55) com o dígito certo. */
function accessKey(number = randomInt(1, 999_999_999)): string {
  const base = `412612${String(randomInt(10_000_000, 99_999_999))}00019955001${String(number).padStart(9, "0")}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}

describe('recebimento de notas contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const as = (email: string, method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const check = (accessKey: unknown, email = MANAGER) => as(email, 'post', '/staff-app/goods-receipts/check').send({ branchId: CENTRO, accessKey });
  const register = (body: Json, email = MANAGER) => as(email, 'post', '/staff-app/goods-receipts').send({ branchId: CENTRO, ...body });

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [MANAGER, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('exige sessão e a permissão de receber', async () => {
    await request(server()).get('/staff-app/goods-receipts').expect(401);
    expect(codeOf(await check(accessKey(), OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await register({ id: uuidv7(), accessKeys: [accessKey()], volumes: 1 }, OPERATOR).expect(403))).toBe('FA002');
    expect(((await as(OPERATOR, 'get', '/staff-app/goods-receipts').expect(200)).body as Json)).toEqual({ branches: [], recent: [] });
    const home = (await as(MANAGER, 'get', '/staff-app/goods-receipts').expect(200)).body as Json;
    expect((home.branches as Json[]).map((branch) => branch.id)).toContain(CENTRO);
  });

  it('confere a chave lida, registra a entrega com os volumes e não recebe a mesma nota de novo', async () => {
    const first = accessKey(1234);
    const second = accessKey();
    expect(codeOf(await check('123').expect(422))).toBe('FA646');
    expect(codeOf(await check(42).expect(422))).toBe('FA646');
    expect((await check(first.replace(/(.{4})/g, '$1 ').trim()).expect(200)).body).toMatchObject({
      accessKey: first, known: false, number: 1234, series: 1,
    });
    const id = uuidv7();
    expect(codeOf(await register({ id, accessKeys: [first], volumes: 0 }).expect(422))).toBe('FA571');
    expect(codeOf(await register({ id, accessKeys: [first], volumes: '3' }).expect(422))).toBe('FA571');
    expect(codeOf(await register({ id, accessKeys: [], volumes: 3 }).expect(422))).toBe('FA005');
    expect(codeOf(await register({ id: 'x', accessKeys: [first], volumes: 3 }).expect(422))).toBe('FA005');
    const done = (await register({ id, accessKeys: [first, second], volumes: 3 }).expect(200)).body as Json;
    expect(done).toMatchObject({ id, volumes: 3, invoices: 2 });
    // Repetir o envio (queda de conexão) devolve o mesmo registro.
    expect((await register({ id, accessKeys: [first, second], volumes: 3 }).expect(200)).body).toMatchObject({ id, invoices: 2 });
    expect(codeOf(await check(first).expect(422))).toBe('FA568');
    expect(codeOf(await register({ id: uuidv7(), accessKeys: [second], volumes: 1 }).expect(422))).toBe('FA568');
    // No app e na retaguarda.
    const home = (await as(MANAGER, 'get', '/staff-app/goods-receipts').expect(200)).body as Json;
    expect((home.recent as Json[])[0]).toMatchObject({ id, volumes: 3 });
    const list = (await as(MANAGER, 'get', `/admin/goods-receipts?branch=${CENTRO}`).expect(200)).body as Json[];
    const row = list.find((item) => item.id === id) as Json;
    expect((row.invoices as Json[]).map((invoice) => invoice.accessKey)).toEqual([first, second]);
    expect(codeOf(await as(MANAGER, 'get', '/admin/goods-receipts?branch=x').expect(422))).toBe('FA005');
    expect((await as(OPERATOR, 'get', '/admin/goods-receipts').expect(200)).body).toEqual([]);
  });
});
