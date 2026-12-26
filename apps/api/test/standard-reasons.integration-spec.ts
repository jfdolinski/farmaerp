// Motivos padrão: o cadastro do cliente e o da Plataforma contra o banco real.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

interface Row {
  id: string;
  reason: string;
  places: string[];
  default_places: string[];
  active: boolean;
}
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

describe('motivos padrão contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: 'farmaerp-dev-123' }).expect(200);
      sessions.set(email, (response.body as { token: string }).token);
    }
  });
  afterAll(() => app.close());

  it('cadastra, altera e oferece nas telas; os da Plataforma ficam separados', async () => {
    const reason = `MOTIVO DE TESTE ${randomInt(1e9)}`;
    const data = { reason, places: ['stock.movement'], defaultPlaces: [], active: true };
    const { id } = (await call('post', '/admin/standard-reasons').send(data).expect(201)).body as { id: string };
    const listed = async (path: string) => (await call('get', path).expect(200)).body as Row[];
    expect((await listed('/admin/standard-reasons')).find((row) => row.id === id)).toMatchObject({ reason, places: ['stock.movement'], active: true });
    expect((await listed('/platform/standard-reasons')).some((row) => row.id === id)).toBe(false);
    expect((await listed('/platform/standard-reasons/options')).some((row) => row.places.includes('platform.enter'))).toBe(true);

    // Quem só opera lê as opções, sem o cadastro.
    const options = (await call('get', '/admin/standard-reasons/options', OPERATOR).expect(200)).body as Row[];
    expect(options.some((row) => row.reason === reason)).toBe(true);
    await call('get', '/admin/standard-reasons', OPERATOR).expect(403);
    await call('post', '/admin/standard-reasons', OPERATOR).send(data).expect(403);
    await call('get', '/platform/standard-reasons/options', OPERATOR).expect(403);

    await call('put', `/admin/standard-reasons/${id}`).send({ ...data, active: false }).expect(200);
    expect((await listed('/admin/standard-reasons/options')).some((row) => row.reason === reason)).toBe(false);

    const refused = async (body: object, status: number, code: string) =>
      expect((await call('post', '/admin/standard-reasons').send(body).expect(status)).body).toMatchObject({ code });
    await refused(data, 409, 'FA437');
    await refused({ ...data, reason: 'OI' }, 422, 'FA438');
    await refused({ ...data, places: 'stock.movement' }, 422, 'FA438');
    await refused({ ...data, reason: `${reason} B`, places: [] }, 422, 'FA438');
  });
});
