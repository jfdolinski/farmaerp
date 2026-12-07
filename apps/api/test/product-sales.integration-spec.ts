// Últimas vendas do produto na janela do desconto, pela rota do terminal, contra o banco real: só o
// terminal chama, quem está no caixa vai junto e o banco devolve as 10 mais recentes da filial.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { generateKeyPairSync, randomInt, sign } from 'node:crypto';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('últimas vendas do produto contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  let operatorId: string;
  let productId: string;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const as = (method: 'get' | 'post', path: string, email = ADMIN) =>
    request(server())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const asTerminal = (path: string) => request(server()).get(path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`);

  beforeAll(async () => {
    const pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    try {
      const { rows } = await pool.query<{ id: string }>(
        `SELECT p.id FROM product p JOIN branch b ON b.id = $1
          WHERE p.deleted_at IS NULL AND p.economic_group_id = (SELECT c.economic_group_id FROM company c WHERE c.id = b.company_id)
          ORDER BY p.created_at LIMIT 1`,
        [CENTRO],
      );
      productId = rows[0].id;
    } finally {
      await pool.end();
    }
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    operatorId = ((await as('get', '/auth/me', OPERATOR).expect(200)).body as Json).userId as string;

    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-HISTORICO', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await as('post', `/admin/pairing/${pairing.code}/claim`).send({ branchId: CENTRO }).expect(201)).body as Json).terminalId as string;
    await as('post', `/admin/terminals/${terminalId}/approve`).send({ name: `Caixa histórico ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip)
      .send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip)
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
  });

  afterAll(async () => {
    await app.close();
  });

  it('o terminal recebe a lista (até 10) com quem está no caixa; sem terminal ou com dado inválido, recusa', async () => {
    const rows = (await asTerminal(`/terminals/product-sales/${productId}?userId=${operatorId}`).expect(200)).body as Json[];
    expect(Array.isArray(rows)).toBe(true);
    expect(rows.length).toBeLessThanOrEqual(10);
    for (const row of rows) expect(Object.keys(row).sort()).toEqual(
      ['discount', 'discount_percent', 'quantity', 'sale_code', 'seller_name', 'sold_at', 'total', 'unit_price'],
    );
    await asTerminal(`/terminals/product-sales/${productId}?userId=x`).expect(422);
    await as('get', `/terminals/product-sales/${productId}?userId=${operatorId}`).expect(401);
  });
});
