// Liberação à distância pela API contra o banco real: o caixa pede e consulta, o gerente responde
// confirmando a senha, e o caixa usa a liberação uma vez. As regras são testadas no banco
// (db/tests/remote-release.test.mjs).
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

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('liberação à distância contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  let operatorId: string;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const as = (email: string, method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const asTerminal = (method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${token}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const ask = (extra: Json = {}) =>
    asTerminal('post', '/terminals/release-requests')
      .send({ operatorId, permission: 'sales.zero_stock_release', description: 'Venda sem estoque: produto de teste', ...extra });
  const answer = (id: string, body: Json, email = ADMIN) => as(email, 'post', `/admin/release-requests/${id}/answer`).send(body);

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    operatorId = ((await as(OPERATOR, 'get', '/auth/me').expect(200)).body as Json).userId as string;
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip()).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-LIB', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await as(ADMIN, 'post', `/admin/pairing/${pairing.code}/claim`).send({ branchId: CENTRO }).expect(201)).body as Json)
      .terminalId as string;
    await as(ADMIN, 'post', `/admin/terminals/${terminalId}/approve`).send({ name: `Caixa liberação ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip())
      .send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip())
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
  });

  afterAll(async () => {
    await app.close();
  });

  it('sem sessão ou sem terminal, responde 401', async () => {
    await request(server()).get('/admin/release-requests').set('X-Forwarded-For', ip()).expect(401);
    await request(server()).post('/terminals/release-requests').set('X-Forwarded-For', ip()).send({}).expect(401);
  });

  it('o caixa pede, o administrador aprova com a senha e o caixa usa uma vez', async () => {
    const asked = (await ask().expect(200)).body as Json;
    expect(asked.status).toBe('pending');
    expect(((await asTerminal('get', `/terminals/release-requests/${asked.id}`).expect(200)).body as Json).status).toBe('pending');

    const pending = ((await as(ADMIN, 'get', '/admin/release-requests').expect(200)).body as Json).pending as Json[];
    expect(pending.find((p) => p.id === asked.id)).toMatchObject({ operation: 'Vender com estoque negativo', coversLimit: true });
    // O operador não tem a permissão: não vê nem responde.
    expect(((await as(OPERATOR, 'get', '/admin/release-requests').expect(200)).body as Json).pending).toEqual([]);

    expect(codeOf(await answer(asked.id, { approve: true, password: 'senha-errada-123' }).expect(422))).toBe('FA409');
    expect(codeOf(await answer(asked.id, { approve: 'sim', password: PASSWORD }).expect(422))).toBe('FA005');
    // Quem pediu não libera para si mesmo.
    expect(codeOf(await answer(asked.id, { approve: true, password: PASSWORD }, OPERATOR).expect(422))).toBe('FA950');
    expect((await answer(asked.id, { approve: true, password: PASSWORD }).expect(200)).body).toMatchObject({ status: 'approved' });
    expect(codeOf(await answer(asked.id, { approve: false, password: PASSWORD, reason: 'Tarde' }).expect(409))).toBe('FA536');

    const approved = (await asTerminal('get', `/terminals/release-requests/${asked.id}`).expect(200)).body as Json;
    expect(approved).toMatchObject({ status: 'approved', releasedBy: { name: expect.any(String) } });
    expect(((await asTerminal('post', `/terminals/release-requests/${asked.id}/consume`).expect(200)).body as Json).status).toBe('used');
    expect(codeOf(await asTerminal('post', `/terminals/release-requests/${asked.id}/consume`).expect(409))).toBe('FA537');

    const recent = ((await as(ADMIN, 'get', '/admin/release-requests').expect(200)).body as Json).recent as Json[];
    expect(recent.find((r) => r.id === asked.id)).toMatchObject({ status: 'used' });
  });

  it('no app: autoriza o aparelho com a senha e responde com a chave dele no lugar da senha', async () => {
    const uuid = async () => ((await ask().expect(200)).body as Json).id as string; // um UUID v7 da central
    const deviceId = await uuid();
    const deviceKey = randomBytes(32).toString('base64url');
    const register = (body: Json, email = ADMIN) => as(email, 'post', '/staff-app/devices').send(body);
    expect(codeOf(await register({ id: deviceId, name: 'Moto G', key: deviceKey, password: 'senha-errada-123' }).expect(422))).toBe('FA409');
    expect(codeOf(await register({ id: deviceId, name: 'Moto G', key: 'curta', password: PASSWORD }).expect(422))).toBe('FA005');
    expect((await register({ id: deviceId, name: 'Moto G', key: deviceKey, password: PASSWORD }).expect(200)).body).toEqual({ id: deviceId, name: 'Moto G' });
    await request(server()).post('/staff-app/devices').set('X-Forwarded-For', ip()).send({}).expect(401);

    const asked = (await ask().expect(200)).body as Json;
    // Chave errada, ou o aparelho de outra pessoa, não libera; e sem senha nem aparelho também não.
    expect(codeOf(await answer(asked.id, { approve: true, deviceId, deviceKey: randomBytes(32).toString('base64url') }).expect(409))).toBe('FA544');
    expect(codeOf(await answer(asked.id, { approve: true, deviceId, deviceKey }, OPERATOR).expect(409))).toBe('FA544');
    expect(codeOf(await answer(asked.id, { approve: true }).expect(422))).toBe('FA005');
    expect((await answer(asked.id, { approve: true, deviceId, deviceKey }).expect(200)).body).toMatchObject({ status: 'approved' });
    expect((await asTerminal('get', `/terminals/release-requests/${asked.id}`).expect(200)).body).toMatchObject({ status: 'approved' });

    // Removido o aparelho, a chave não vale mais; a senha continua valendo.
    expect(codeOf(await as(OPERATOR, 'post', `/staff-app/devices/${deviceId}/revoke`).expect(404))).toBe('FA006');
    await as(ADMIN, 'post', `/staff-app/devices/${deviceId}/revoke`).expect(200);
    const again = (await ask().expect(200)).body as Json;
    expect(codeOf(await answer(again.id, { approve: false, deviceId, deviceKey, reason: 'Teste' }).expect(409))).toBe('FA544');
    await answer(again.id, { approve: false, password: PASSWORD, reason: 'Teste' }).expect(200);
  });

  it('recusa com motivo, desistência do caixa e pedido inválido', async () => {
    const asked = (await ask({ limitType: 'sale_discount', value: 25 }).expect(200)).body as Json;
    expect(codeOf(await answer(asked.id, { approve: false, password: PASSWORD }).expect(422))).toBe('FA302');
    await answer(asked.id, { approve: false, password: PASSWORD, reason: 'Desconto alto demais' }).expect(200);
    expect((await asTerminal('get', `/terminals/release-requests/${asked.id}`).expect(200)).body)
      .toMatchObject({ status: 'denied', reason: 'Desconto alto demais' });

    const other = (await ask().expect(200)).body as Json;
    await asTerminal('post', `/terminals/release-requests/${other.id}/cancel`).expect(200);
    expect(codeOf(await answer(other.id, { approve: true, password: PASSWORD }).expect(409))).toBe('FA536');

    expect(codeOf(await ask({ description: '' }).expect(422))).toBe('FA005');
    expect(codeOf(await ask({ value: 'dez' }).expect(422))).toBe('FA005');
    expect(codeOf(await ask({ permission: 'nao.existe' }).expect(422))).toBe('FA005');
    expect(codeOf(await asTerminal('get', '/terminals/release-requests/019a0000-0000-7000-8000-00000000ffff').expect(404))).toBe('FA006');
  });
});
