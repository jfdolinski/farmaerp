// Atalho do PDV para a retaguarda pela API contra o banco real: o terminal pede o endereço de
// acesso para quem está no caixa e o navegador troca o código por uma sessão. As regras são
// testadas no banco (db/tests/web-access-link.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { generateKeyPairSync, randomInt, sign } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const WEB = 'https://retaguarda.teste';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('acesso à retaguarda pelo PDV contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  let operatorId: string;
  const sessions = new Map<string, string>();
  const savedWeb = process.env.WEB_URL;
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const post = (path: string, bearer?: string) => {
    const call = request(server()).post(path).set('X-Forwarded-For', ip());
    return bearer ? call.set('Authorization', `Bearer ${bearer}`) : call;
  };
  const me = (bearer: string) => request(server()).get('/auth/me').set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${bearer}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const open = (userId: unknown) => post('/terminals/web-access', token).send({ userId });
  const redeem = (code: unknown) => post('/auth/web-access').send({ code });
  const codeIn = (url: string) => url.slice(url.indexOf('#') + 1);

  beforeAll(async () => {
    process.env.WEB_URL = WEB;
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await post('/auth/login').send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    operatorId = ((await me(sessions.get(OPERATOR)!).expect(200)).body as Json).userId as string;
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await post('/terminals/pairing/requests').send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-WEB', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await post(`/admin/pairing/${pairing.code}/claim`, sessions.get(ADMIN)).send({ branchId: CENTRO }).expect(201)).body as Json)
      .terminalId as string;
    await post(`/admin/terminals/${terminalId}/approve`, sessions.get(ADMIN)).send({ name: `Caixa retaguarda ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await post('/terminals/auth/challenge').send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await post('/terminals/auth/token').send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json)
      .accessToken as string;
  });

  afterAll(async () => {
    if (savedWeb === undefined) delete process.env.WEB_URL;
    else process.env.WEB_URL = savedWeb;
    await app.close();
  });

  it('o terminal pede o endereço e o navegador entra na conta da pessoa, uma vez só', async () => {
    const created = (await open(operatorId).expect(200)).body as Json;
    expect(created.url).toMatch(/^https:\/\/retaguarda\.teste\/entrar-pelo-pdv#[A-Za-z0-9_-]{43}$/);
    expect(new Date(created.expiresAt as string).getTime()).toBeGreaterThan(Date.now());
    expect(new Date(created.expiresAt as string).getTime()).toBeLessThan(Date.now() + 90_000);

    const code = codeIn(created.url as string);
    const entered = (await redeem(code).expect(200)).body as Json;
    expect(entered).toEqual({ token: expect.any(String), mustChangePassword: false });
    expect(((await me(entered.token as string).expect(200)).body as Json).userId).toBe(operatorId);

    expect(codeOf(await redeem(code).expect(401))).toBe('FA261');
    // Sair encerra só a sessão aberta pelo atalho.
    await post('/auth/logout', entered.token as string).send({}).expect(200);
    await me(entered.token as string).expect(401);
    await me(sessions.get(OPERATOR)!).expect(200);
  });

  it('endereço novo cancela o anterior; código errado ou malformado é recusado', async () => {
    const first = codeIn(((await open(operatorId).expect(200)).body as Json).url as string);
    const second = codeIn(((await open(operatorId).expect(200)).body as Json).url as string);
    expect(second).not.toBe(first);
    expect(codeOf(await redeem(first).expect(401))).toBe('FA261');
    expect(codeOf(await redeem('A'.repeat(43)).expect(401))).toBe('FA261');
    for (const bad of [undefined, 12, '', 'curto', `${second}x`]) {
      expect(codeOf(await redeem(bad).expect(401))).toBe('FA261');
    }
    await redeem(second).expect(200);
  });

  it('só o terminal pede; pessoa desconhecida e retaguarda sem endereço são recusadas', async () => {
    await post('/terminals/web-access').send({ userId: operatorId }).expect(401);
    await post('/terminals/web-access', sessions.get(ADMIN)).send({ userId: operatorId }).expect(401);
    expect(codeOf(await open('não é uuid').expect(422))).toBe('FA005');
    expect(codeOf(await open('019a0000-0000-7000-8000-00000000ffff').expect(403))).toBe('FA260');

    delete process.env.WEB_URL;
    try {
      expect(codeOf(await open(operatorId).expect(503))).toBe('FA262');
    } finally {
      process.env.WEB_URL = WEB;
    }
  });

  it('botão Retaguarda do PDV: só o endereço, sem código; só o terminal pede', async () => {
    const get = (bearer?: string) => {
      const call = request(server()).get('/terminals/web-url').set('X-Forwarded-For', ip());
      return bearer ? call.set('Authorization', `Bearer ${bearer}`) : call;
    };
    expect((await get(token).expect(200)).body).toEqual({ url: `${WEB}/` });
    await get().expect(401);
    await get(sessions.get(ADMIN)).expect(401);

    delete process.env.WEB_URL;
    try {
      expect(codeOf(await get(token).expect(503))).toBe('FA262');
    } finally {
      process.env.WEB_URL = WEB;
    }
  });
});
