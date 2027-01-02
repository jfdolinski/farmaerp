// Descontos automáticos e grupos de clientes contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import {
  AppLogger,
  createPinoLogger,
} from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const BRANCH_CENTRO = '019a0000-0000-7000-8000-000000000005';
const BRANCH_SUL = '019a0000-0000-7000-8000-000000000006';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
type Method = 'get' | 'post' | 'patch';

function gtin(): string {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base
    .split('')
    .reverse()
    .reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

describe('descontos automáticos contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: Method, path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const newProduct = async () => {
    const barcode = gtin();
    await call('post', '/admin/products')
      .send({ displayName: `Regra ${randomBytes(4).toString('hex')}`, barcode })
      .expect(201);
    return barcode;
  };

  beforeAll(async () => {
    const destination = new Writable({
      write(_chunk: Buffer, _encoding, callback) {
        callback();
      },
    });
    const moduleFixture = await Test.createTestingModule({
      imports: [AppModule],
    })
      .overrideProvider(AppLogger)
      .useValue(new AppLogger(createPinoLogger(destination)))
      .compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();

    for (const email of [ADMIN, MANAGER]) {
      const response = await request(app.getHttpServer())
        .post('/auth/login')
        .set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD })
        .expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('sem sessão, responde 401', async () => {
    await request(app.getHttpServer()).get('/admin/rules').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('cria, lista, simula e encerra descontos; recusa tipo sem os campos e quem não pode', async () => {
    const barcode = await newProduct();
    const group = ((await call('post', '/admin/customer-groups').send({ name: `Idosos ${randomBytes(3).toString('hex')}` }).expect(201)).body as Json).id as string;
    expect(((await call('get', '/admin/customer-groups').expect(200)).body as Json[]).some((g) => g.id === group)).toBe(true);
    const product = ((await call('post', '/admin/discount-rules').send({
      name: 'Produto 10%', kind: 'product', level: 'product', productLookup: barcode, percent: 10, stacking: 'cumulative', branchId: BRANCH_CENTRO,
    }).expect(201)).body as Json).id as string;
    const buyPay = ((await call('post', '/admin/discount-rules').send({
      name: 'Leve 3 pague 2', kind: 'buy_x_pay_y', level: 'product', productLookup: barcode, buyQuantity: 3, payQuantity: 2, stacking: 'exclusive', branchId: BRANCH_CENTRO,
    }).expect(201)).body as Json).id as string;
    const list = (await call('get', `/admin/discount-rules?branch=${BRANCH_CENTRO}`).expect(200)).body as Json[];
    expect(list.find((r) => r.id === buyPay)).toMatchObject({ status: 'active', buy_quantity: 3, pay_quantity: 2, stacking: 'exclusive' });

    const simulated = (await call('post', '/admin/discount-rules/simulate').send({
      branchId: BRANCH_CENTRO, lines: [{ product: barcode, quantity: 3, unitPrice: 10 }, { product: barcode, quantity: 1, unitPrice: 10 }],
      paymentMethods: ['pix'],
    }).expect(200)).body as Json[];
    // 3 unidades: leve 3 pague 2 (exclusiva, R$ 10) passa dos 10% (R$ 3); 1 unidade: só os 10%.
    expect(simulated[0]).toMatchObject({ line: 1, total_cents: 1000, applied: [{ rule_id: buyPay, name: 'LEVE 3 PAGUE 2' }] });
    expect(simulated[1].applied.map((a: Json) => a.rule_id)).toContain(product);
    // Na Loja Sul as regras do Centro não valem.
    const south = (await call('post', '/admin/discount-rules/simulate').send({ branchId: BRANCH_SUL, lines: [{ product: barcode, quantity: 3, unitPrice: 10 }] }).expect(200)).body as Json[];
    expect(south[0].applied.map((a: Json) => a.rule_id)).not.toContain(buyPay);

    expect(codeOf(await call('post', '/admin/discount-rules').send({ name: 'Sem grupo', kind: 'customer_group', level: 'store_default', percent: 5, stacking: 'cumulative' }).expect(422))).toBe('FA826');
    expect(codeOf(await call('post', '/admin/discount-rules').send({ name: 'Promo', kind: 'promotion', level: 'store_default', percent: 5, stacking: 'cumulative' }).expect(422))).toBe('FA827');
    expect(codeOf(await call('post', '/admin/discount-rules').send({ name: 'x', kind: 'product', level: 'store_default', percent: 5.12345, stacking: 'cumulative' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/discount-rules/simulate').send({ branchId: BRANCH_CENTRO, lines: [] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/discount-rules/simulate').send({ branchId: BRANCH_CENTRO, lines: [{ product: '0000000000000', quantity: 1, unitPrice: 1 }] }).expect(404))).toBe('FA006');
    expect(codeOf(await call('post', '/admin/discount-rules', MANAGER).send({ name: 'GERENTE', kind: 'product', level: 'store_default', percent: 5, stacking: 'cumulative' }).expect(403))).toBe('FA002');

    await call('post', `/admin/discount-rules/${product}/end`).expect(200);
    await call('post', `/admin/discount-rules/${buyPay}/end`).expect(200);
    const history = (await call('get', '/admin/discount-rules?historico=1').expect(200)).body as Json[];
    expect(history.find((r) => r.id === product)).toMatchObject({ status: 'ended' });
    expect(codeOf(await call('post', `/admin/discount-rules/${product}/end`).expect(404))).toBe('FA006');

    await call('post', `/admin/customer-groups/${group}`).send({ name: 'Idosos renomeado' }).expect(200);
    await call('post', `/admin/customer-groups/${group}/delete`).expect(200);
    expect(codeOf(await call('post', `/admin/customer-groups/${group}/delete`).expect(404))).toBe('FA006');
  });

  it('consulta de preços: acha o produto pelo código de barras e recusa pedido incompleto', async () => {
    const barcode = await newProduct();
    const lookup = async (branch: string, code: string) => (await call('get', `/admin/price-lookup?branch=${branch}&code=${code}`).expect(200)).body as Json;
    const before = await lookup(BRANCH_CENTRO, barcode);
    expect(before).toMatchObject({ found: true, barcode });
    expect(await lookup(BRANCH_CENTRO, '0000000000000')).toEqual({ found: false });
    expect(codeOf(await call('get', `/admin/price-lookup?branch=${BRANCH_CENTRO}`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/price-lookup?code=${barcode}`).expect(422))).toBeTruthy();
    // O produto novo ainda não tem preço: o cálculo com desconto é testado no banco.
    expect(before.price).toBeNull();
  });

  it('prorroga descontos, com o erro em cada um, e lista os que terminam em até dois dias', async () => {
    const found = (await call('get', `/admin/discount-rules/product?codigo=${await newProduct()}`).expect(200)).body as Json;
    const day = (offset: number) => new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10);
    const name = `PRORROGAR ${randomBytes(4).toString('hex')}`.toUpperCase();
    const row = { level: 'product', kind: 'promotion', targetId: found.product.id, stacking: 'exclusive', branchId: BRANCH_CENTRO, start: day(0), end: day(1), percent: 10 };
    await call('post', '/admin/discount-rules/batch').send({ name, rows: [row] }).expect(200);
    const saved = async () => ((await call('get', `/admin/discount-rules/page?query=${encodeURIComponent(name)}`).expect(200)).body as Json).rows[0] as Json;
    const { id, valid_to: before, extension } = await saved();
    expect(extension).toBeNull();
    const ending = (await call('get', '/admin/discount-rules/ending').expect(200)).body as Json;
    expect(ending).toMatchObject({ from: day(0), to: day(2) });
    expect(ending.total).toBeGreaterThan(0);
    expect(((await call('get', '/admin/discount-rules/ending', MANAGER).expect(200)).body as Json).total).toBe(0);

    const bad = (await call('post', '/admin/discount-rules/extend').send({ rows: [{ id, end: day(1) }] }).expect(200)).body as Json;
    expect(bad).toEqual({ extended: 0, renewed: 0, errors: [{ id, code: 'FA467', message: 'A nova data final precisa ser depois da atual.' }] });
    expect((await call('post', '/admin/discount-rules/extend').send({ rows: [{ id, end: day(20) }] }).expect(200)).body).toEqual({ extended: 1, renewed: 0, errors: [] });
    const after = await saved();
    expect(after.id).toBe(id);
    expect(after.extension).toMatchObject({ previous_end: before, user_name: expect.any(String) });
    expect(codeOf(await call('post', '/admin/discount-rules/extend').send({ rows: [] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/discount-rules/extend').send({ rows: [{ id, end: 'amanhã' }] }).expect(422))).toBe('FA005');
    await call('post', `/admin/discount-rules/${id}/end`).expect(200);
  });

  it('novo desconto em tabela: acha pelo código de barras e grava a lista de uma vez, com o erro na linha', async () => {
    const barcode = await newProduct();
    const found = (await call('get', `/admin/discount-rules/product?codigo=${barcode}`).expect(200)).body as Json;
    expect(found.product).toMatchObject({ barcode });
    expect((await call('get', '/admin/discount-rules/product?codigo=0000000000000').expect(200)).body).toEqual({ product: null });
    expect(codeOf(await call('get', '/admin/discount-rules/product').expect(422))).toBe('FA005');

    const day = (offset: number) => new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10);
    const row = { level: 'product', kind: 'promotion', targetId: found.product.id, stacking: 'exclusive', branchId: null, start: day(0), end: day(5) };
    const bad = (await call('post', '/admin/discount-rules/batch')
      .send({ name: 'Promoção de teste', rows: [{ ...row, promoPrice: 5 }, { ...row, percent: 10, start: day(5), end: day(1) }] })
      .expect(200)).body as Json;
    expect(bad).toEqual({ created: 0, errors: [{ line: 2, code: 'FA565', message: expect.any(String) }] });

    const done = (await call('post', '/admin/discount-rules/batch')
      .send({ name: 'Promoção de teste', rows: [{ ...row, promoPrice: 5 }] })
      .expect(200)).body as Json;
    expect(done).toEqual({ created: 1, errors: [] });
    // Os outros tipos e alvos na mesma lista; Leve X, pague Y não precisa do fim.
    const buyPay = { ...row, kind: 'buy_x_pay_y', buyQuantity: 3, payQuantity: 2, end: null, branchId: BRANCH_CENTRO };
    const other = (await call('post', '/admin/discount-rules/batch')
      .send({ name: 'Leve 3 pague 2 em lote', rows: [buyPay, { ...buyPay, level: 'store_default', targetId: null, buyQuantity: 90, payQuantity: 89 }] })
      .expect(200)).body as Json;
    expect(other).toEqual({ created: 2, errors: [] });
    const wrong = (await call('post', '/admin/discount-rules/batch')
      .send({ name: 'x', rows: [{ ...buyPay, buyQuantity: null }] }).expect(200)).body as Json;
    expect(wrong).toEqual({ created: 0, errors: [{ line: 1, code: 'FA826', message: expect.any(String) }] });
    expect(codeOf(await call('post', '/admin/discount-rules/batch').send({ name: 'x', rows: [{ ...row, start: '15/12/2026' }] }).expect(422))).toBe('FA005');
  });

  it('condições do produto: o que vale para ele, com filtro por situação', async () => {
    const barcode = await newProduct();
    const product = ((await call('get', `/admin/products?q=${barcode}`).expect(200)).body as Json[])[0].id as string;
    const discount = ((await call('post', '/admin/discount-rules')
      .send({ name: 'À vista do produto', kind: 'payment_method', paymentMethod: 'cash', level: 'product', productLookup: barcode, percent: 7, stacking: 'cumulative', branchId: BRANCH_CENTRO })
      .expect(201)).body as Json).id as string;
    const read = async (query = '') => (await call('get', `/admin/products/${product}/conditions${query}`).expect(200)).body as Json;
    const found = async (query = '') => ((await read(query)).rows as Json[]).find((r) => r.id === discount);
    expect(await found()).toMatchObject({ source: 'discount', level: 'product', status: 'active', data: { kind: 'payment_method', payment_method: 'cash', percent: 7 } });
    expect(await found('?status=ended')).toBeUndefined();
    await call('post', `/admin/discount-rules/${discount}/end`).expect(200);
    expect(await found()).toBeUndefined();
    expect(await found('?status=ended')).toMatchObject({ status: 'ended' });
    expect(codeOf(await call('get', `/admin/products/${product}/conditions?status=qualquer`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/products/${product}/conditions?page=0`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/products/019a0000-0000-7000-8000-00000000ffff/conditions').expect(404))).toBe('FA006');
  });

  it('grade: página filtrada com os dados do produto e encerramento de vários de uma vez', async () => {
    const barcode = await newProduct();
    const mark = randomBytes(4).toString('hex');
    const create = async (name: string, extra: Json = {}) =>
      ((await call('post', '/admin/discount-rules').send({ name: `${name} ${mark}`, kind: 'product', level: 'store_default', percent: 5, stacking: 'cumulative', ...extra }).expect(201)).body as Json).id as string;
    const onProduct = await create('Grade produto', { level: 'product', productLookup: barcode, branchId: BRANCH_CENTRO });
    const network = await create('Grade rede');
    const other = await create('Grade outra', { stacking: 'exclusive' });

    const page = (await call('get', `/admin/discount-rules/page?query=${mark}`).expect(200)).body as Json;
    expect(page).toMatchObject({ total: 3, page: 1 });
    expect((page.rows as Json[]).find((r) => r.id === onProduct)).toMatchObject({ barcode, status: 'active', branch_id: BRANCH_CENTRO, product_code: expect.any(Number) });
    const byBarcode = (await call('get', `/admin/discount-rules/page?query=${barcode}&branch=${BRANCH_CENTRO}&level=product`).expect(200)).body as Json;
    expect((byBarcode.rows as Json[]).map((r) => r.id)).toEqual([onProduct]);
    const exclusive = (await call('get', `/admin/discount-rules/page?query=${mark}&stacking=exclusive&branch=network&pageSize=1`).expect(200)).body as Json;
    expect([exclusive.total, (exclusive.rows as Json[])[0].id]).toEqual([1, other]);
    expect(codeOf(await call('get', '/admin/discount-rules/page?status=qualquer').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/discount-rules/page?page=abc').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/discount-rules/page?branch=abc').expect(422))).toBe('FA005');

    // Lote: recusa lista vazia, id inválido, quem não pode e um desconto que não existe (nada muda).
    expect(codeOf(await call('post', '/admin/discount-rules/end').send({ ids: [] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/discount-rules/end').send({ ids: ['x'] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/discount-rules/end', MANAGER).send({ ids: [network] }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/discount-rules/end').send({ ids: [network, '019a0000-0000-7000-8000-00000000ffff'] }).expect(404))).toBe('FA006');
    expect(((await call('get', `/admin/discount-rules/page?query=${mark}&status=active`).expect(200)).body as Json).total).toBe(3);
    expect((await call('post', '/admin/discount-rules/end').send({ ids: [onProduct, network] }).expect(200)).body).toEqual({ ended: 2 });
    expect((((await call('get', `/admin/discount-rules/page?query=${mark}`).expect(200)).body as Json).rows as Json[]).map((r) => r.id)).toEqual([other]);
    expect(((await call('get', `/admin/discount-rules/page?query=${mark}&status=ended`).expect(200)).body as Json).total).toBe(2);
    await call('post', `/admin/discount-rules/${other}/end`).expect(200);
  });
});
