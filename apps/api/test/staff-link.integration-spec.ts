// Vínculo do Suri Equipe por código pela API contra o banco real: a pessoa gera o código com a
// sessão da retaguarda e o celular o troca por uma sessão própria. As regras são testadas no banco
// (db/tests/staff-app-link.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('vínculo do app do funcionário contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const post = (path: string, token?: string) => {
    const call = request(server()).post(path).set('X-Forwarded-For', ip());
    return token ? call.set('Authorization', `Bearer ${token}`) : call;
  };
  const me = (token: string) => request(server()).get('/auth/me').set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${token}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const redeem = (code: unknown) => post('/staff-app/link/redeem').send({ code });

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await post('/auth/login').send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('gera o código com sessão e o celular entra com ele, uma vez só', async () => {
    await post('/staff-app/link').expect(401);
    const created = (await post('/staff-app/link', sessions.get(OPERATOR)).expect(200)).body as Json;
    expect(created.code).toMatch(/^[A-HJ-NP-Z2-9]{8}$/);
    expect(new Date(created.expiresAt as string).getTime()).toBeGreaterThan(Date.now());

    // O app aceita o código como a pessoa digita: minúsculas, com hífen e espaços.
    const typed = `${(created.code as string).slice(0, 4).toLowerCase()}-${(created.code as string).slice(4)} `;
    const entered = (await redeem(typed).expect(200)).body as Json;
    expect(entered).toEqual({ token: expect.any(String), mustChangePassword: false });
    expect(entered.token).not.toBe(sessions.get(OPERATOR));
    const operator = (await me(sessions.get(OPERATOR)!).expect(200)).body as Json;
    expect(((await me(entered.token as string).expect(200)).body as Json).userId).toBe(operator.userId);

    expect(codeOf(await redeem(created.code).expect(401))).toBe('FA561');
    // Sair do app encerra só a sessão do celular.
    await post('/auth/logout', entered.token as string).send({}).expect(200);
    await me(entered.token as string).expect(401);
    await me(sessions.get(OPERATOR)!).expect(200);
  });

  it('código novo cancela o anterior; código errado ou malformado é recusado', async () => {
    const first = ((await post('/staff-app/link', sessions.get(ADMIN)).expect(200)).body as Json).code as string;
    const second = ((await post('/staff-app/link', sessions.get(ADMIN)).expect(200)).body as Json).code as string;
    expect(second).not.toBe(first);
    expect(codeOf(await redeem(first).expect(401))).toBe('FA561');
    for (const code of ['', 'ABC', 'ABCD-EFG0', 'A'.repeat(41), 12345678, null]) {
      expect(codeOf(await redeem(code).expect(401))).toBe('FA561');
    }
    expect(codeOf(await post('/staff-app/link/redeem').send({}).expect(401))).toBe('FA561');
    await redeem(second).expect(200);
  });
});
