// Consulta de vendas do PDV pela API contra o banco real: todas as lojas, a 2ª via da nota guardada
// na central e os dados do cupom de conferência. As regras são testadas no banco
// (db/tests/pdv-sales-search.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { generateKeyPairSync, randomBytes, randomInt, sign } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';
const OPERATOR_ID = '019a0000-0000-7000-8000-000000000009';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

let clockMs = Date.now();
function uuidV7() {
  clockMs += 1;
  const bytes = randomBytes(16);
  bytes.writeUIntBE(clockMs, 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

describe('consulta de vendas do PDV contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  let adminId: string;
  let operatorId: string;
  let series: number;
  let sessionId: string;
  let sequence = 0;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const call = (method: 'get' | 'post', path: string, bearer?: string) => {
    const made = request(server())[method](path).set('X-Forwarded-For', ip());
    return bearer ? made.set('Authorization', `Bearer ${bearer}`) : made;
  };
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const push = (items: Json[]) =>
    call('post', '/terminals/sync/push', token).send({
      items: items.map((item) => { sequence += 1; return { id: uuidV7(), sequence, ...item }; }),
    });
  const print = (saleId: string, what: string, userId: unknown = adminId) =>
    call('get', `/terminals/sale-search/sale/${saleId}/${what}?userId=${String(userId)}`, token);
  const base = Math.floor(Date.now() / 1000) % 800000 + 1000;
  let offset = 0;

  async function sale() {
    const number = base + offset++;
    const id = uuidV7();
    expect((await push([{ kind: 'sale', payload: {
      id, number, cash_session_id: sessionId, operator_id: OPERATOR_ID, seller_id: OPERATOR_ID, customer_id: null,
      sold_at: new Date().toISOString(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: DIPIRONA, quantity: 2, unit_price: 12.9, discount: 0, total: 25.8 }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 25.8, change: 0 }], subtotal: 25.8, discount_total: 0, total: 25.8,
    } }]).expect(200)).body.results[0]).toMatchObject({ status: 'applied' });
    return { id, number };
  }

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await call('post', '/auth/login').send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    adminId = ((await call('get', '/auth/me', sessions.get(ADMIN)).expect(200)).body as Json).userId as string;
    operatorId = ((await call('get', '/auth/me', sessions.get(OPERATOR)).expect(200)).body as Json).userId as string;
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await call('post', '/terminals/pairing/requests').send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-CONSULTA', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await call('post', `/admin/pairing/${pairing.code}/claim`, sessions.get(ADMIN)).send({ branchId: CENTRO }).expect(201)).body as Json)
      .terminalId as string;
    await call('post', `/admin/terminals/${terminalId}/approve`, sessions.get(ADMIN)).send({ name: `Caixa consulta ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await call('post', '/terminals/auth/challenge').send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await call('post', '/terminals/auth/token').send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json)
      .accessToken as string;
    const fiscal = ((await call('post', '/terminals/sync/pull', token).send({ cursor: null }).expect(200)).body as Json)
      .items.find((item: Json) => item.type === 'fiscal')?.data as Json;
    series = (fiscal.series as Json[]).find((row) => row.model === '65')?.series as number;
    sessionId = uuidV7();
    await push([{ kind: 'cash_session_open', payload: { id: sessionId, operator_id: OPERATOR_ID, opened_at: new Date().toISOString(), opening_float: 0 } }]).expect(200);
  });

  afterAll(async () => {
    await app.close();
  });

  it('2ª via: a nota autorizada guardada na central; sem nota, o aviso FA345', async () => {
    const sold = await sale();
    const accessKey = `35261111222333000181650${String(series).padStart(3, '0')}${String(sold.number).padStart(9, '0')}1${String(randomInt(1e8)).padStart(8, '0')}`;
    const xml = `<?xml version="1.0" encoding="UTF-8"?><NFe xmlns="http://www.portalfiscal.inf.br/nfe"><infNFe Id="NFe${accessKey}" versao="4.00">${'<x/>'.repeat(30)}</infNFe>`
      + '<infNFeSupl><qrCode>https://qr.exemplo/?p=1</qrCode><urlChave>https://consulta.exemplo</urlChave></infNFeSupl></NFe>';
    expect((await push([{ kind: 'nfce', payload: {
      id: uuidV7(), sale_id: sold.id, series, number: sold.number, access_key: accessKey, environment: 2, emission_type: 1, status: 'authorized',
      protocol: '135260000000123', status_code: '100', reason: 'Autorizado o uso da NF-e', xml,
      emitted_at: new Date().toISOString(), authorized_at: new Date().toISOString(),
    } }]).expect(200)).body.results[0]).toMatchObject({ status: 'applied' });

    const reprint = (await print(sold.id, 'reprint').expect(200)).body as Json;
    expect(reprint).toMatchObject({ sale_id: sold.id, access_key: accessKey, status: 'authorized', model: '65', series, number: sold.number, xml });

    const pending = await sale();
    const refused = await print(pending.id, 'reprint').expect(409);
    expect(codeOf(refused)).toBe('FA345');
  });

  it('cupom de conferência: vendedor e o código de barras do produto com a quantidade', async () => {
    const sold = await sale();
    const coupon = (await print(sold.id, 'check-coupon').expect(200)).body as Json;
    expect(coupon).toMatchObject({ sale_id: sold.id, branch: { name: expect.any(String) }, seller: { code: expect.any(Number) }, invoice_document: null });
    expect(coupon.items).toEqual([expect.objectContaining({ line: 1, product_id: DIPIRONA, quantity: 2, scan_code: expect.stringMatching(/^\d+$/) })]);
  });

  it('todas as lojas na lista; sem a permissão ou com o pedido errado, recusa', async () => {
    const sold = await sale();
    const from = new Date(Date.now() - 3_600_000).toISOString();
    const to = new Date(Date.now() + 3_600_000).toISOString();
    const list = (await call('get', `/terminals/sale-search?userId=${adminId}&from=${from}&to=${to}&allBranches=1`, token).expect(200)).body as Json;
    expect((list.rows as Json[]).find((row) => row.id === sold.id)).toMatchObject({ here: true, branch: expect.any(String) });
    expect(codeOf(await call('get', `/terminals/sale-search?userId=${adminId}&from=${from}&to=${to}&allBranches=sim`, token))).toBe('FA005');
    expect(codeOf(await print(sold.id, 'nota'))).toBe('FA005');
    expect(codeOf(await print(uuidV7(), 'check-coupon'))).toBe('FA006');
    // O operador do seed não tem a permissão de consultar vendas no PDV.
    expect(codeOf(await print(sold.id, 'check-coupon', operatorId))).toBe('FA002');
  });
});
