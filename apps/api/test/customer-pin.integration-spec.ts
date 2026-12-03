// PIN do cliente pela API contra o banco real: criar, errar, bloquear e ver os saldos, sem PIN no log.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createHash, generateKeyPairSync, randomInt, sign } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const ADMIN_EMAIL = 'admin@farmaerp.test';
const OPERATOR_EMAIL = 'operador@farmaerp.test';
const DEV_PASSWORD = 'farmaerp-dev-123';
const BRANCH_CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('PIN do cliente contra o banco real', () => {
  let app: INestApplication<App>;
  let ip: string;
  let token: string;
  let logged = '';
  let adminId: string;
  let terminalId: string;
  const sessions = new Map<string, string>();
  const server = () => app.getHttpServer();
  const as = (email: string, method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const asTerminal = (method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  beforeAll(async () => {
    const destination = new Writable({ write(chunk: Buffer, _encoding, callback) { logged += chunk.toString(); callback(); } });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
    for (const email of [ADMIN_EMAIL, OPERATOR_EMAIL]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: DEV_PASSWORD }).expect(200)).body as Json).token as string);
    }
    // Terminal de verdade, como no PDV.
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-PIN', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    adminId = ((await as(ADMIN_EMAIL, 'get', '/auth/me').expect(200)).body as Json).userId as string;
    terminalId = ((await as(ADMIN_EMAIL, 'post', `/admin/pairing/${pairing.code}/claim`).send({ branchId: BRANCH_CENTRO }).expect(201)).body as Json)
      .terminalId as string;
    await as(ADMIN_EMAIL, 'post', `/admin/terminals/${terminalId}/approve`).send({ name: `Caixa PIN ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip)
      .send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip)
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
  });

  afterAll(async () => {
    await app.close();
  });

  const CUSTOMER = '019a0000-0000-7000-8000-000000000032';
  const pinPath = `/terminals/customers/${CUSTOMER}/pin`;
  const balances = (pin: unknown) => asTerminal('post', `/terminals/customers/${CUSTOMER}/balances`).send({ pin });

  it('cria, confere, bloqueia no quinto erro e troca; o PIN nunca vai para o log', async () => {
    const operatorId = adminId;
    expect(codeOf(await balances('8051').expect(404))).toBe('FA519');
    for (const weak of ['1111', '1234', '9876', '123', '1234567', 8051, null]) {
      expect(codeOf(await asTerminal('post', pinPath).send({ operatorId, pin: weak }).expect(422))).toBe('FA965');
    }
    await asTerminal('post', pinPath).send({ operatorId, pin: '8051' }).expect(200);
    expect((await asTerminal('get', pinPath).expect(200)).body).toEqual({ hasPin: true, locked: false });
    expect((await balances('8051').expect(200)).body).toEqual(expect.any(Object));
    for (let i = 0; i < 4; i += 1) expect(codeOf(await balances('7093').expect(422))).toBe('FA517');
    expect(codeOf(await balances('7093').expect(429))).toBe('FA518');
    // Bloqueado: nem o certo entra.
    expect(codeOf(await balances('8051').expect(429))).toBe('FA518');
    await asTerminal('post', pinPath).send({ operatorId, pin: '640925' }).expect(200);
    await balances('640925').expect(200);
    expect(codeOf(await balances('8051').expect(422))).toBe('FA517');
    expect(codeOf(await balances({}).expect(422))).toBe('FA517');
    expect(logged).not.toMatch(/"pin":|640925/);
    await request(server()).post(`/terminals/customers/${CUSTOMER}/balances`).set('X-Forwarded-For', ip).send({ pin: '8051' }).expect(401);
  });
});
