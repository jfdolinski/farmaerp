// Comparecimento por geolocalização pela API contra o banco real: a filial ganha um ponto e um
// raio, o funcionário registra a presença pelo app e o gerente consulta o dia. As regras são
// testadas no banco (db/tests/attendance.test.mjs).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const LAT = -23.561414;
const LON = -46.655881;

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('comparecimento contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const as = (email: string, method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const location = (body: Json, email = ADMIN) => as(email, 'post', `/admin/attendance/branches/${CENTRO}/location`).send(body);
  const register = (body: Json, email = OPERATOR) => as(email, 'post', '/staff-app/attendance').send(body);

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    // A filial do seed volta a ficar sem localização.
    await location({ latitude: null, longitude: null, radius: null });
    await app.close();
  });

  it('a localização da filial é de quem administra a estrutura e aparece no cadastro', async () => {
    expect(codeOf(await location({ latitude: LAT, longitude: LON, radius: 100 }, MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await location({ latitude: LAT, longitude: LON, radius: 10 }).expect(422))).toBe('FA548');
    expect(codeOf(await location({ latitude: LAT, longitude: LON, radius: 100.5 }).expect(422))).toBe('FA548');
    expect(codeOf(await location({ latitude: 'x', longitude: LON, radius: 100 }).expect(422))).toBe('FA005');
    await location({ latitude: LAT, longitude: LON, radius: 100 }).expect(200);
    const branches = ((await as(ADMIN, 'get', '/admin/structure').expect(200)).body as Json).branches as Json[];
    expect(branches.find((b) => b.id === CENTRO)).toMatchObject({ latitude: LAT, longitude: LON, attendance_radius_m: 100 });
  });

  it('o funcionário registra a presença dentro do raio; fora, recebe a distância e nada é gravado', async () => {
    const outside = (await register({ latitude: LAT + 0.005, longitude: LON, accuracy: 10 }).expect(200)).body as Json;
    expect(outside).toMatchObject({ status: 'outside', branchName: expect.any(String), radiusM: 100 });
    expect(outside.distanceM).toBeGreaterThan(500);

    expect(codeOf(await register({ latitude: LAT, longitude: LON, accuracy: 300 }).expect(422))).toBe('FA551');
    expect(codeOf(await register({ latitude: LAT, longitude: LON, accuracy: 10, mocked: true }).expect(422))).toBe('FA552');
    expect(codeOf(await register({ latitude: LAT, longitude: LON }).expect(422))).toBe('FA005');
    expect(codeOf(await register({ latitude: LAT, longitude: LON, accuracy: 10, mocked: 'sim' }).expect(422))).toBe('FA005');
    await request(server()).post('/staff-app/attendance').set('X-Forwarded-For', ip()).send({}).expect(401);

    const done = (await register({ latitude: LAT + 0.0003, longitude: LON, accuracy: 10 }).expect(200)).body as Json;
    expect(done).toMatchObject({ status: 'registered', branchName: outside.branchName });
    const mine = ((await as(OPERATOR, 'get', '/staff-app/attendance').expect(200)).body as Json).entries as Json[];
    expect(mine[0]).toMatchObject({ id: done.id, branchName: outside.branchName });
  });

  it('o gerente consulta o dia da filial; sem a permissão, não', async () => {
    const operatorId = ((await as(OPERATOR, 'get', '/auth/me').expect(200)).body as Json).userId as string;
    const report = (await as(MANAGER, 'get', `/admin/attendance?branch=${CENTRO}`).expect(200)).body as Json;
    expect(report.branchId).toBe(CENTRO);
    expect((report.branches as Json[]).find((b) => b.id === CENTRO)).toMatchObject({ hasLocation: true });
    expect((report.present as Json[]).find((p) => p.userId === operatorId)).toMatchObject({ count: expect.any(Number) });
    expect((report.absent as Json[]).find((p) => p.userId === operatorId)).toBeUndefined();

    const past = (await as(MANAGER, 'get', `/admin/attendance?branch=${CENTRO}&day=2020-01-02`).expect(200)).body as Json;
    expect(past.present).toEqual([]);
    expect((past.absent as Json[]).some((p) => p.userId === operatorId)).toBe(true);

    expect(codeOf(await as(MANAGER, 'get', '/admin/attendance?day=ontem').expect(422))).toBe('FA005');
    expect(codeOf(await as(OPERATOR, 'get', '/admin/attendance').expect(403))).toBe('FA002');
  });
});
