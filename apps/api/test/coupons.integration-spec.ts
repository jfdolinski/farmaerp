// Cupons de desconto contra o banco real, com o seed de desenvolvimento: cadastro e apuração na
// retaguarda; reserva, liberação e cupom ganho no caixa.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { generateKeyPairSync, randomInt, randomUUID, sign } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';
const DEMO_CUSTOMER = '019a0000-0000-7000-8000-000000000032';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('cupons de desconto contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const admin = (method: 'get' | 'post', path: string, email = ADMIN) =>
    request(server())[method](`/admin${path}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const terminal = (path: string) =>
    request(server()).post(`/terminals/coupons${path}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const day = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
  const row = async (id: string) =>
    (((await admin('get', `/coupons?from=${day}&to=${day}`).expect(200)).body as Json).rows as Json[]).find((item) => item.id === id);

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    // Terminal de verdade na filial Centro.
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows', deviceName: 'CAIXA-CUPOM', appVersion: '0.2.30', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await admin('post', `/pairing/${pairing.code}/claim`).send({ branchId: CENTRO }).expect(201)).body as Json).terminalId as string;
    await admin('post', `/terminals/${terminalId}/approve`).send({ name: `Caixa cupom ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip).send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip)
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
  });

  afterAll(async () => {
    await app.close();
  });

  it('retaguarda: cadastra, confere os dados, pausa e encerra', async () => {
    expect(codeOf(await admin('get', `/coupons?from=${day}&to=${day}`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await admin('get', '/coupons?from=ontem&to=hoje').expect(422))).toBe('FA005');
    const code = `API${randomInt(1e9)}`;
    const data = {
      name: 'Divulgador API', origin: 'partner', discountKind: 'percent', discountValue: 10, code, partnerName: 'Parceiro de teste',
      commissionPercent: 5, oncePerCustomer: false, branchIds: [], departmentIds: [],
    };
    expect(codeOf(await admin('post', '/coupons', OPERATOR).send(data).expect(403))).toBe('FA002');
    expect(codeOf(await admin('post', '/coupons').send({ ...data, discountValue: null }).expect(422))).toBe('FA005');
    expect(codeOf(await admin('post', '/coupons').send({ ...data, discountKind: 'amount', minTotal: 5 }).expect(422))).toBe('FA455');
    expect(codeOf(await admin('post', '/coupons').send({ ...data, code: 'com espaço' }).expect(422))).toBe('FA448');
    const { id } = (await admin('post', '/coupons').send(data).expect(201)).body as Json;
    expect(codeOf(await admin('post', '/coupons').send(data).expect(409))).toBe('FA447');
    expect(await row(id)).toMatchObject({ code, status: 'active', uses: 0, commission_percent: 5 });

    const held = (await terminal('/reserve').send({ code: code.toLowerCase(), customerId: null }).expect(200)).body as Json;
    expect(held).toMatchObject({ code, discount_kind: 'percent', discount_value: 10, departments: [] });
    expect((await terminal('/release').send({ reservationId: held.reservation_id }).expect(200)).body).toEqual({ status: 'released' });
    expect(codeOf(await terminal('/reserve').send({ code: 'NAOEXISTE' }).expect(422))).toBe('FA832');

    await admin('post', `/coupons/${id}/status`).send({ action: 'pause' }).expect(200);
    expect(codeOf(await terminal('/reserve').send({ code }).expect(422))).toBe('FA450');
    expect(codeOf(await admin('post', `/coupons/${id}/status`).send({ action: 'apagar' }).expect(422))).toBe('FA005');
    await admin('post', `/coupons/${id}/status`).send({ action: 'end' }).expect(200);
    expect(await row(id)).toMatchObject({ status: 'ended' });
  });

  it('caixa: pergunta se a venda deu cupom', async () => {
    const { id } = (await admin('post', '/coupons').send({
      name: 'Volte API', origin: 'period', discountKind: 'amount', discountValue: 5, minTotal: 20, periodTotal: 9_000_000, periodDays: 1, validityDays: 10,
    }).expect(201)).body as Json;
    const mine = async (sale: string, total: number) =>
      (((await terminal('/award').send({ saleId: sale, customerId: DEMO_CUSTOMER, items: [{ productId: DIPIRONA, total }] }).expect(200)).body as Json)
        .coupons as Json[]).filter((coupon) => coupon.campaign_id === id);
    expect(await mine(randomUUID(), 10)).toEqual([]);
    const sale = randomUUID();
    const [coupon] = await mine(sale, 9_000_000);
    expect(coupon.code).toMatch(/^K\d{10}$/);
    expect(await mine(sale, 9_000_000)).toEqual([coupon]);
    expect(await row(id)).toMatchObject({ issued: 1, redeemed: 0 });
    expect(codeOf(await terminal('/award').send({ saleId: sale, customerId: DEMO_CUSTOMER, items: [] }).expect(422))).toBe('FA005');
    expect(codeOf(await terminal('/award').send({ saleId: sale, customerId: DEMO_CUSTOMER, items: [{ productId: DIPIRONA, total: 1.234 }] }).expect(422))).toBe('FA005');
    await admin('post', `/coupons/${id}/status`).send({ action: 'end' }).expect(200);
  });
});
