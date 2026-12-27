// Preços da concorrência pela API contra o banco real e um Catálogo falso (HTTP local): uma chamada em
// lote com a chave da filial, cidade da filial primeiro, permissão nova e Catálogo fora do ar. Também no
// PDV, pelo terminal. Nada sai para o Catálogo de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createServer, IncomingMessage, Server } from 'node:http';
import { AddressInfo } from 'node:net';
import { generateKeyPairSync, randomInt, sign } from 'node:crypto';
import { Writable } from 'node:stream';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { CatalogSyncService } from './../src/catalog/catalog-sync.service.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const KEY = 'cat_chave_concorrencia_123';
type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('preços da concorrência contra o banco real', () => {
  let app: INestApplication<App>;
  let catalog: Server;
  let base: string;
  let service: CatalogSyncService;
  let token: string;
  let adminId: string;
  let operatorId: string;
  let product: { id: string; code: string };
  let city: string;
  let state: string;
  let down = false;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const asked: { path: string; key: string | undefined; body: Json | null }[] = [];
  const server = () => app.getHttpServer();
  const as = (method: 'get' | 'post' | 'put' | 'delete', path: string, email = ADMIN) =>
    request(server())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const asTerminal = (path: string) => request(server()).post(path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  const sales = () => [
    { price: 15.9, city: 'LONDRINA', uf: 'PR', store_name: 'Farmácia Longe', sold_at: '2026-12-02T10:00:00Z' },
    { price: 13.9, city: city.toUpperCase(), uf: state, store_name: 'Farmácia Perto', sold_at: '2026-12-04T10:00:00Z', list_price: 23.84, discount: 9.94 },
    { price: 0, city: city, uf: state, store_name: 'Sem preço' },
  ];

  function answer(req: IncomingMessage, body: Json | null): { status: number; body: unknown } {
    if (down) return { status: 500, body: { error: 'fora' } };
    if (req.headers['x-api-key'] !== KEY) return { status: 401, body: { error: 'Chave inválida' } };
    if (req.url === '/api/v1/categories') return { status: 200, body: [] };
    if (req.url === '/api/v1/competitor-prices' && req.method === 'POST') {
      const items = (body?.items ?? []) as Json[];
      return {
        status: 200,
        body: { items: items.map((item) => ({ key: item.key, product_id: 7, prices: (item.barcodes as string[]).includes(product.code) ? sales() : [] })) },
      };
    }
    return { status: 404, body: { error: 'Rota não encontrada' } };
  }

  beforeAll(async () => {
    catalog = createServer((req, res) => {
      let raw = '';
      req.on('data', (chunk: Buffer) => (raw += chunk.toString()));
      req.on('end', () => {
        const body = raw ? (JSON.parse(raw) as Json) : null;
        asked.push({ path: req.url ?? '', key: req.headers['x-api-key'] as string | undefined, body });
        const { status, body: out } = answer(req, body);
        res.writeHead(status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(out));
      });
    });
    await new Promise<void>((resolve) => catalog.listen(0, '127.0.0.1', resolve));
    base = `http://127.0.0.1:${(catalog.address() as AddressInfo).port}`;

    const pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    try {
      const { rows } = await pool.query<{ id: string; code: string; city: string; state: string }>(
        `SELECT p.id, pb.code, b.city, b.state FROM product p
           JOIN product_barcode pb ON pb.product_id = p.id AND pb.deleted_at IS NULL AND NOT pb.is_internal
           JOIN branch b ON b.id = $1
          WHERE p.deleted_at IS NULL AND p.economic_group_id = (SELECT c.economic_group_id FROM company c WHERE c.id = b.company_id)
          ORDER BY p.created_at LIMIT 1`,
        [CENTRO],
      );
      product = { id: rows[0].id, code: rows[0].code };
      city = rows[0].city || 'Curitiba';
      state = rows[0].state;
      if (!rows[0].city) await pool.query('UPDATE branch SET city = $2 WHERE id = $1', [CENTRO, city]);
    } finally {
      await pool.end();
    }

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(new Writable({ write: (_c, _e, cb) => cb() })))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    service = app.get(CatalogSyncService);
    service.useCatalog(base);
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    adminId = ((await as('get', '/auth/me').expect(200)).body as Json).userId as string;
    operatorId = ((await as('get', '/auth/me', OPERATOR).expect(200)).body as Json).userId as string;

    // Terminal de verdade, como no PDV.
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-CONCORRENCIA', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await as('post', `/admin/pairing/${pairing.code}/claim`).send({ branchId: CENTRO }).expect(201)).body as Json).terminalId as string;
    await as('post', `/admin/terminals/${terminalId}/approve`).send({ name: `Caixa concorrência ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip)
      .send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip)
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
  });

  afterAll(async () => {
    await as('delete', `/admin/catalog-keys/${CENTRO}`).expect(200);
    service.useCatalog(null);
    await app.close();
    await new Promise((resolve) => catalog.close(resolve));
  });

  it('sem chave na filial: avisa que a ligação não está configurada, sem falar com o Catálogo', async () => {
    await as('delete', `/admin/catalog-keys/${CENTRO}`).expect(200);
    const before = asked.length;
    expect(codeOf(await as('post', '/catalog/competitor-prices').send({ productIds: [product.id] }).expect(409))).toBe('FA228');
    expect(asked.length).toBe(before);
    await as('put', `/admin/catalog-keys/${CENTRO}`).send({ key: KEY }).expect(200);
  });

  it('retaguarda: uma chamada com a chave da filial; a cidade da filial primeiro, sem as vendas sem preço', async () => {
    const before = asked.length;
    const body = (await as('post', '/catalog/competitor-prices').send({ productIds: [product.id], branchId: CENTRO }).expect(200)).body as Json;
    expect(asked.length).toBe(before + 1);
    expect(asked.at(-1)).toMatchObject({ path: '/api/v1/competitor-prices', key: KEY });
    expect(asked.at(-1)?.body?.items[0]).toMatchObject({ key: product.id });
    expect(asked.at(-1)?.body?.items[0].barcodes).toContain(product.code);
    expect(body.city).toBe(city.toUpperCase());
    const [item] = body.items as Json[];
    expect(item.product_id).toBe(product.id);
    expect(item.prices.map((p: Json) => [p.store_name, p.price, p.same_city])).toEqual([
      ['Farmácia Perto', 13.9, true],
      ['Farmácia Longe', 15.9, false],
    ]);
    expect(item.prices[0]).toMatchObject({ list_price: 23.84, discount: 9.94 });
    expect(item.all).toEqual({ count: 2, min: 13.9, average: 14.9, max: 15.9 });
    expect(item.city).toEqual({ count: 1, min: 13.9, average: 13.9, max: 13.9 });
  });

  it('sem a permissão nova: recusa antes de falar com o Catálogo; dados errados também', async () => {
    const before = asked.length;
    expect(codeOf(await as('post', '/catalog/competitor-prices', OPERATOR).send({ productIds: [product.id] }).expect(403))).toBe('FA002');
    expect(codeOf(await as('post', '/catalog/competitor-prices').send({ productIds: [] }).expect(422))).toBe('FA005');
    expect(codeOf(await as('post', '/catalog/competitor-prices').send({ productIds: ['x'] }).expect(422))).toBe('FA005');
    expect(asked.length).toBe(before);
  });

  it('análise de preço: produtos com estoque pela permissão e o resumo do Catálogo sem a lista das vendas', async () => {
    const analysis = (await as('get', `/admin/price-analysis?branch=${CENTRO}`).expect(200)).body as Json;
    expect(analysis).toMatchObject({ branch_id: CENTRO, can_see_cost: true });
    expect((analysis.rows as Json[]).every((row) => row.stock > 0)).toBe(true);
    expect(codeOf(await as('get', '/admin/price-analysis', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await as('get', '/admin/price-analysis?branch=x').expect(422))).toBe('FA005');

    const body = (await as('post', '/catalog/competitor-prices/summary').send({ productIds: [product.id], branchId: CENTRO }).expect(200)).body as Json;
    expect(body.items).toEqual([{
      product_id: product.id,
      all: { count: 2, min: 13.9, average: 14.9, max: 15.9, latest: '2026-12-04T10:00:00.000Z' },
      city: { count: 1, min: 13.9, average: 13.9, max: 13.9, latest: '2026-12-04T10:00:00.000Z' },
    }]);
    expect(codeOf(await as('post', '/catalog/competitor-prices/summary', OPERATOR).send({ productIds: [product.id] }).expect(403))).toBe('FA002');
  });

  it('produto vinculado: o número do item no Catálogo vai na consulta', async () => {
    const external = String(randomInt(1e6, 1e7));
    const pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    try {
      const previous = (await pool.query<{ id: string | null }>('SELECT catalog_product_id AS id FROM product WHERE id = $1', [product.id])).rows[0].id;
      const item = (await pool.query<{ id: string }>("INSERT INTO catalog_product (source_key, name) VALUES ($1, 'Item da concorrência') RETURNING id", [`catalogo:${external}`])).rows[0].id;
      await pool.query('UPDATE product SET catalog_product_id = $2 WHERE id = $1', [product.id, item]);
      try {
        await as('post', '/catalog/competitor-prices').send({ productIds: [product.id], branchId: CENTRO }).expect(200);
        expect(asked.at(-1)?.body?.items[0].product_id).toBe(Number(external));
      } finally {
        await pool.query('UPDATE product SET catalog_product_id = $2 WHERE id = $1', [product.id, previous]);
      }
    } finally {
      await pool.end();
    }
  });

  it('Catálogo fora do ar: aviso próprio, com nova tentativa', async () => {
    down = true;
    try {
      expect(codeOf(await as('post', '/catalog/competitor-prices').send({ productIds: [product.id] }).expect(503))).toBe('FA583');
    } finally {
      down = false;
    }
  });

  it('PDV: só o operador com a permissão, pelo terminal; a cidade é a da filial do terminal', async () => {
    expect(codeOf(await asTerminal('/terminals/competitor-prices').send({ operatorId, productId: product.id }).expect(403))).toBe('FA002');
    const body = (await asTerminal('/terminals/competitor-prices').send({ operatorId: adminId, productId: product.id }).expect(200)).body as Json;
    expect(body.city).toBe(city.toUpperCase());
    expect(body.items[0].prices[0]).toMatchObject({ store_name: 'Farmácia Perto', same_city: true });
    // Sem terminal: não entra.
    await request(server()).post('/terminals/competitor-prices').set('X-Forwarded-For', ip).send({ operatorId: adminId, productId: product.id }).expect(401);
  });
});
