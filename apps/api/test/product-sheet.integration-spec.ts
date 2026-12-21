// Manutenção de produtos em planilha contra o banco real, com o seed de desenvolvimento.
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
import { PRODUCT_SHEET_CONTENT_TYPE } from './../src/products/product-sheet.controller.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

function gtin(): string {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base
    .split('')
    .reverse()
    .reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

describe('planilha de produtos contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const newIp = () =>
    `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const newProduct = async (displayName: string) =>
    (
      (
        await call('post', '/admin/products')
          .send({ displayName, barcode: gtin() })
          .expect(201)
      ).body as { id: string }
    ).id;
  const page = async (query: string) =>
    (await call('get', `/admin/product-sheet?${query}`).expect(200))
      .body as Json;
  const send = (body: Json, email = ADMIN) =>
    call('post', '/admin/product-sheet', email)
      .set('Content-Type', PRODUCT_SHEET_CONTENT_TYPE)
      .send(JSON.stringify(body));
  const item = (row: Json, changes: Json) => ({
    id: row.id as string,
    version: String(row.version),
    changes,
    was: { price: row.price as number | null, status: row.status as string },
  });
  const tag = () => `PLANILHA ${randomBytes(4).toString('hex').toUpperCase()}`;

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
    for (const email of [ADMIN, OPERATOR]) {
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

  it('sem sessão responde 401', async () => {
    for (const path of [
      '/admin/product-sheet',
      '/admin/product-sheet/options',
    ]) {
      await request(app.getHttpServer())
        .get(path)
        .set('X-Forwarded-For', newIp())
        .expect(401);
    }
  });

  it('lê por páginas, com filtros e ordem, e recusa parâmetro inválido', async () => {
    const word = tag();
    await newProduct(`${word} B`);
    await newProduct(`${word} A`);
    const q = `q=${encodeURIComponent(word)}`;
    const first = await page(`${q}&limite=1`);
    expect([
      first.total,
      first.items.map((row: Json) => row.name as string),
    ]).toEqual([2, [`${word} A`]]);
    expect((await page(`${q}&limite=1&inicio=1`)).items[0].name).toBe(
      `${word} B`,
    );
    expect((await page(`${q}&desc=1`)).items[0].name).toBe(`${word} B`);
    expect(
      (
        await page(
          `${q}&fabricante=vazio&departamento=vazio&tipo=resale&situacao=active&ordem=price`,
        )
      ).total,
    ).toBe(2);
    expect((await page(`${q}&situacao=inactive`)).total).toBe(0);
    for (const bad of [
      'tipo=nada',
      'situacao=x',
      'ordem=preço',
      'inicio=-1',
      'limite=501',
      'departamento=1',
      'q=a&q=b',
      'curva=E',
      'cadastro_de=2026-02-30',
      'filial=1',
      'vendas=talvez',
      'vendas_de=0002-01-01',
      'atualizacao_ate=ontem',
    ]) {
      const response = await call('get', `/admin/product-sheet?${bad}`).expect(
        422,
      );
      expect((response.body as Json).code, bad).toBe('FA005');
    }
  });

  it('curva, períodos e ordem por qualquer coluna', async () => {
    const all = (await page('limite=1')).total as number;
    const total = async (query: string) => (await page(query)).total as number;
    expect(await total('cadastro_de=2000-01-01&atualizacao_de=2000-01-01')).toBe(all);
    expect(await total('cadastro_ate=2000-01-01')).toBe(0);
    expect(await total('atualizacao_ate=2000-01-01')).toBe(0);
    expect(await total('vendas_de=2000-01-01&vendas_ate=2000-01-02')).toBe(0);
    expect(await total('vendas_de=2000-01-01&vendas_ate=2000-01-02&vendas=sem')).toBe(all);
    expect((await total('curva=A')) + (await total('curva=none'))).toBeLessThanOrEqual(all);
    for (const sort of ['stock', 'ncm', 'price_family', 'origin'])
      expect(await total(`ordem=${sort}&desc=1`), sort).toBe(all);
  });

  it('opções: permissões na rede e fabricantes', async () => {
    const options = (
      await call('get', '/admin/product-sheet/options').expect(200)
    ).body as Json;
    expect(options.can).toEqual({
      manage: true,
      price: true,
      status: true,
      stock: true,
      sales: true,
    });
    expect(Array.isArray(options.manufacturers)).toBe(true);
    expect(Array.isArray(options.branches)).toBe(true);
  });

  it('salva só o que mudou e devolve as linhas novas', async () => {
    const word = tag();
    await newProduct(word);
    const [row] = (await page(`q=${encodeURIComponent(word)}`)).items as Json[];
    const response = await send({
      items: [
        item(row, {
          ownManufacturer: 'marca x',
          price: 12.5,
          status: 'blocked',
        }),
      ],
      reason: 'Tabela',
    }).expect(200);
    const result = response.body as Json;
    expect([result.saved, result.errors]).toEqual([1, []]);
    expect(result.rows[0]).toMatchObject({
      id: row.id,
      name: word,
      manufacturer: 'MARCA X',
      price: 12.5,
      status: 'blocked',
    });
    expect(Number(result.rows[0].version)).toBeGreaterThan(Number(row.version));
  });

  it('com erro nada é gravado, e a resposta traz todos com o texto do catálogo', async () => {
    const word = tag();
    await newProduct(`${word} A`);
    await newProduct(`${word} B`);
    const [one, two] = (await page(`q=${encodeURIComponent(word)}`))
      .items as Json[];
    const result = (
      await send({
        items: [
          item(one, { displayName: `${word} NOVO`, price: 3 }),
          item(two, {
            displayName: ' ',
            unit: 'ZZ',
            fractionQuantity: 1e9,
            categoryId: 'x',
          }),
        ],
      }).expect(200)
    ).body as Json;
    expect(result.saved).toBe(0);
    const errors = result.errors as Json[];
    expect(
      errors.every(
        (error) => error.product_id === two.id && error.message && error.action,
      ),
    ).toBe(true);
    expect(
      errors
        .map((error) => [error.field as string, error.code as string])
        .sort((x, y) => x[0].localeCompare(y[0])),
    ).toEqual([
      ['categoryId', 'FA005'],
      ['displayName', 'FA216'],
      ['fractionQuantity', 'FA609'],
      ['unit', 'FA766'],
    ]);
    expect(
      ((await page(`q=${encodeURIComponent(word)}`)).items as Json[]).map(
        (row) => row.name as string,
      ),
    ).toEqual([`${word} A`, `${word} B`]);
  });

  it('mudado por outra pessoa: erro e os dados de agora', async () => {
    const word = tag();
    const id = await newProduct(word);
    const [row] = (await page(`q=${encodeURIComponent(word)}`)).items as Json[];
    await call('post', `/admin/products/${id}/prices`)
      .send({ price: 9 })
      .expect(201);
    const result = (
      await send({ items: [item(row, { price: 8 })] }).expect(200)
    ).body as Json;
    expect(result.errors).toHaveLength(1);
    expect(result.errors[0]).toMatchObject({ product_id: id, field: 'price', code: 'FA390' });
    expect(result.rows[0]).toMatchObject({ id, price: 9 });
  });

  it('CEST próprio também pelo cadastro', async () => {
    const word = tag();
    const id = await newProduct(word);
    await request(app.getHttpServer())
      .patch(`/admin/products/${id}/tax-info`)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(ADMIN)}`)
      .send({ ownCest: '13.001.00' })
      .expect(200);
    expect(
      (await page(`q=${encodeURIComponent(word)}`)).items[0].own_cest,
    ).toBe('1300100');
  });

  it('500 produtos com muitas mudanças cabem no pedido; o operador não grava', async () => {
    const word = tag();
    await newProduct(word);
    const [row] = (await page(`q=${encodeURIComponent(word)}`)).items as Json[];
    const items = Array.from({ length: 500 }, (_, index) => ({
      ...item(row, {
        displayName: 'X'.repeat(200),
        ownManufacturer: 'Y'.repeat(200),
      }),
      id: `019a0000-0000-7000-8fff-${String(index).padStart(12, '0')}`,
    }));
    expect(
      ((await send({ items }).expect(200)).body as Json).errors,
    ).toHaveLength(500);
    const denied = (
      await send(
        { items: [item(row, { displayName: 'Não' })] },
        OPERATOR,
      ).expect(200)
    ).body as Json;
    expect(denied.errors[0]).toMatchObject({
      field: 'displayName',
      code: 'FA002',
    });
  });

  it.each([
    [{}],
    [{ items: [] }],
    [{ items: [{ id: 'x', version: '1', changes: { displayName: 'A' } }] }],
    [
      {
        items: [
          {
            id: '019a0000-0000-7000-8000-000000000027',
            version: '1',
            changes: { displayName: { a: 1 } },
          },
        ],
      },
    ],
    [
      {
        items: [
          {
            id: '019a0000-0000-7000-8000-000000000027',
            version: 'um',
            changes: { displayName: 'A' },
          },
        ],
      },
    ],
    [
      {
        items: [
          {
            id: '019a0000-0000-7000-8000-000000000027',
            version: '1',
            changes: { nada: 'A' },
          },
        ],
      },
    ],
  ])('recusa pedido malformado %#', async (body) => {
    const response = await send(body).expect(422);
    expect((response.body as Json).code).toBe('FA005');
  });
});
