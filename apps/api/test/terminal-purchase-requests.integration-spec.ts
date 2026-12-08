// Anotação e encomenda pelo PDV, pela API contra o banco real: o lançamento sobe pela fila do
// terminal, e o caixa consulta as pendentes da loja e marca a entrega. As regras são testadas no
// banco (db/tests/pdv-purchase-request.test.mjs).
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
const DEMO_CUSTOMER = '019a0000-0000-7000-8000-000000000032';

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

describe('anotação e encomenda pelo PDV contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  let operatorId: string;
  let sequence = 0;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const call = (method: 'get' | 'post', path: string, bearer?: string) => {
    const made = request(server())[method](path).set('X-Forwarded-For', ip());
    return bearer ? made.set('Authorization', `Bearer ${bearer}`) : made;
  };
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const push = (payloads: Json[]) =>
    call('post', '/terminals/sync/push', token).send({
      items: payloads.map((payload) => { sequence += 1; return { id: uuidV7(), sequence, kind: 'purchase_request', payload }; }),
    });
  const pending = (userId: unknown = operatorId) => call('get', `/terminals/purchase-requests?userId=${String(userId)}`, token);
  const deliver = (id: string, userId: unknown = operatorId) => call('post', `/terminals/purchase-requests/${id}/deliver`, token).send({ userId });

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await call('post', '/auth/login').send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    operatorId = ((await call('get', '/auth/me', sessions.get(OPERATOR)).expect(200)).body as Json).userId as string;
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await call('post', '/terminals/pairing/requests').send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-ENCOMENDA', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await call('post', `/admin/pairing/${pairing.code}/claim`, sessions.get(ADMIN)).send({ branchId: CENTRO }).expect(201)).body as Json)
      .terminalId as string;
    await call('post', `/admin/terminals/${terminalId}/approve`, sessions.get(ADMIN)).send({ name: `Caixa encomenda ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await call('post', '/terminals/auth/challenge').send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await call('post', '/terminals/auth/token').send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json)
      .accessToken as string;
  });

  afterAll(async () => {
    await app.close();
  });

  it('sem terminal, responde 401; dados malformados, 422', async () => {
    await call('get', `/terminals/purchase-requests?userId=${operatorId}`).expect(401);
    await call('get', `/terminals/purchase-requests?userId=${operatorId}`, sessions.get(ADMIN)).expect(401);
    await call('post', `/terminals/purchase-requests/${uuidV7()}/deliver`).send({ userId: operatorId }).expect(401);
    expect(codeOf(await pending('nada').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/terminals/purchase-requests', token).expect(422))).toBe('FA005');
    expect(codeOf(await deliver('nada').expect(422))).toBe('FA005');
    expect(codeOf(await deliver(uuidV7(), 'nada').expect(422))).toBe('FA005');
  });

  it('o caixa lança pela fila, vê nas pendentes e entrega a encomenda uma vez', async () => {
    const note = { id: uuidV7(), kind: 'note', product_id: DIPIRONA, quantity: null, customer_id: null, note: 'acabou na prateleira', user_id: operatorId };
    const order = { id: uuidV7(), kind: 'customer_order', product_id: DIPIRONA, quantity: 2, customer_id: DEMO_CUSTOMER, note: null, user_id: operatorId };
    const pushed = (await push([note, order]).expect(200)).body as Json;
    expect((pushed.results as Json[]).map((r) => r.status)).toEqual(['applied', 'applied']);

    const list = (await pending().expect(200)).body as Json;
    const requests = list.requests as Json[];
    expect(requests.find((r) => r.id === note.id)).toMatchObject({ kind: 'note', status: 'open', note: 'acabou na prateleira', canDeliver: false });
    const shown = requests.find((r) => r.id === order.id) as Json;
    expect(shown).toMatchObject({ kind: 'customer_order', status: 'open', productId: DIPIRONA, quantity: 2, canDeliver: true });
    expect(typeof shown.customerName).toBe('string');
    expect(list.total).toBeGreaterThanOrEqual(2);

    // O comprador vê na retaguarda.
    const web = (await call('get', `/admin/purchase-requests?branch=${CENTRO}`, sessions.get(ADMIN)).expect(200)).body as Json;
    expect((web.requests as Json[]).some((r) => r.id === order.id)).toBe(true);

    expect((await deliver(order.id).expect(200)).body).toEqual({ id: order.id, status: 'delivered' });
    expect(codeOf(await deliver(order.id).expect(409))).toBe('FA259');
    expect(codeOf(await deliver(note.id).expect(409))).toBe('FA259');
    expect(codeOf(await deliver(uuidV7()).expect(404))).toBe('FA006');
    expect((((await pending().expect(200)).body as Json).requests as Json[]).some((r) => r.id === order.id)).toBe(false);
  });

  it('pessoa desconhecida não consulta nem entrega', async () => {
    expect(codeOf(await pending(uuidV7()).expect(403))).toBe('FA002');
    expect(codeOf(await deliver(uuidV7(), uuidV7()).expect(403))).toBe('FA002');
  });
});
