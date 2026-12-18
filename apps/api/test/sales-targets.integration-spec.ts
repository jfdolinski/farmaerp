// Metas por quantidade, produto e fabricante contra o banco real: lançar, mudar, listar com o
// atingido, tirar e recusar o inválido. O cálculo é testado no banco (db/tests/sales-target.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

function gtin(): string {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base.split('').reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

describe('metas por quantidade, produto e fabricante contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const users = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'delete', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const month = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date()).slice(0, 7);
  const tag = randomBytes(4).toString('hex');
  const maker = `Fabricante API ${tag}`;
  const barcode = gtin();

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
      users.set(email, ((await call('get', '/auth/me', email).expect(200)).body as Json).userId as string);
    }
    // Um produto com fabricante próprio, pela importação de planilha.
    await call('post', '/admin/products/import').set('Content-Type', 'text/csv')
      .send(`Código anterior;Código de barras;Descrição;Fabricante;Preço de venda\nMETA-${tag};${barcode};Produto meta ${tag};${maker};10,00\n`).expect(200);
  });

  afterAll(async () => {
    await app.close();
  });

  it('sem sessão, responde 401', async () => {
    await request(app.getHttpServer()).get(`/admin/sales-targets?month=${month}`).set('X-Forwarded-For', ip()).expect(401);
  });

  it('lança, muda, lista com o atingido e tira', async () => {
    const body = { branchId: CENTRO, month, kind: 'manufacturer', manufacturer: maker.toUpperCase(), measure: 'revenue', amount: 1500.5 };
    const id = ((await call('post', '/admin/sales-targets').send(body).expect(200)).body as Json).id as string;
    expect(((await call('post', '/admin/sales-targets').send({ ...body, amount: '2000' }).expect(200)).body as Json).id).toBe(id);
    const byProduct = ((await call('post', '/admin/sales-targets')
      .send({ branchId: CENTRO, month, kind: 'product', product: barcode, sellerId: users.get(OPERATOR), amount: 12 }).expect(200)).body as Json).id as string;

    const list = (await call('get', `/admin/sales-targets?month=${month}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(list).toMatchObject({ month: `${month}-01`, branches: [{ branch_id: CENTRO, can_manage: true }], sellers: expect.any(Array) });
    expect((list.targets as Json[]).find((t) => t.id === id)).toMatchObject({
      kind: 'manufacturer', measure: 'revenue', amount: 2000, achieved: 0, pct: 0, manufacturer: maker.toUpperCase(), seller_id: null, can_manage: true,
    });
    expect((list.targets as Json[]).find((t) => t.id === byProduct)).toMatchObject({
      kind: 'product', measure: 'quantity', amount: 12, product_name: `Produto meta ${tag}`.toUpperCase(), seller_id: users.get(OPERATOR),
    });

    // O operador não lança, mas vê a própria meta.
    const own = (await call('get', `/admin/sales-targets?month=${month}`, OPERATOR).expect(200)).body as Json;
    expect((own.targets as Json[]).map((t) => t.id)).toContain(byProduct);
    expect((own.targets as Json[]).every((t) => t.seller_id === users.get(OPERATOR))).toBe(true);
    expect(codeOf(await call('post', '/admin/sales-targets', OPERATOR).send(body).expect(403))).toBe('FA002');
    expect(codeOf(await call('delete', `/admin/sales-targets/${id}`, OPERATOR).expect(403))).toBe('FA002');

    expect((await call('get', `/admin/sales-targets/manufacturers?q=${encodeURIComponent(`api ${tag}`)}`).expect(200)).body).toEqual([maker.toUpperCase()]);

    await call('delete', `/admin/sales-targets/${id}`).expect(200);
    await call('delete', `/admin/sales-targets/${byProduct}`).expect(200);
    expect(codeOf(await call('delete', `/admin/sales-targets/${id}`).expect(404))).toBe('FA006');
  });

  it('recusa mês, tipo, valor e alvo inválidos', async () => {
    const base = { branchId: CENTRO, month, kind: 'quantity', amount: 10 };
    expect(codeOf(await call('get', '/admin/sales-targets?month=2026-1').expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, month: '2026' }).expect(422))).toBe('FA533');
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, amount: 'dez' }).expect(422))).toBe('FA533');
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, amount: 0 }).expect(422))).toBe('FA533');
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, kind: 'outro' }).expect(422))).toBe('FA533');
    // Meta de cupons: quantidade inteira de vendas no mês.
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, kind: 'coupons', amount: 10.5 }).expect(422))).toBe('FA533');
    const coupons = (await call('post', '/admin/sales-targets').send({ ...base, kind: 'coupons', amount: 900 })).body as Json;
    expect(typeof coupons.id).toBe('string');
    const listed = ((await call('get', `/admin/sales-targets?month=${month}`).expect(200)).body as Json).targets as Json[];
    expect(listed.find((item) => item.id === coupons.id)).toMatchObject({ kind: 'coupons', measure: 'quantity', amount: 900 });
    await call('delete', `/admin/sales-targets/${coupons.id}`).expect(200);
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, kind: 'product', product: `x${tag}` }).expect(422))).toBe('FA970');
    expect(codeOf(await call('post', '/admin/sales-targets').send({ ...base, kind: 'manufacturer', manufacturer: `Ninguém ${tag}` }).expect(404))).toBe('FA534');
  });
});
