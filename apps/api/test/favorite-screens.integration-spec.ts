// Telas favoritas pela API contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const MANAGER = 'gerente@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('telas favoritas contra o banco real', () => {
  let app: INestApplication<App>;
  let session = '';
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'put') =>
    request(app.getHttpServer())[method]('/admin/favorite-screens').set('X-Forwarded-For', ip).set('Authorization', `Bearer ${session}`);

  beforeAll(async () => {
    const destination = new Writable({ write(_chunk: Buffer, _encoding, callback) { callback(); } });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    session = ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
      .send({ email: MANAGER, password: PASSWORD }).expect(200)).body as Json).token as string;
  });

  afterAll(async () => {
    await app.close();
  });

  it('marca, lista e desmarca; caminho inválido dá FA299', async () => {
    const href = `/tela-${randomInt(1e6)}`;
    expect((await call('put').send({ href, favorite: true }).expect(200)).body).toContain(href);
    expect((await call('get').expect(200)).body).toContain(href);
    expect((await call('put').send({ href, favorite: false }).expect(200)).body).not.toContain(href);
    for (const body of [{ href: 'sem-barra', favorite: true }, { href: '/x', favorite: 'sim' }, { favorite: true }]) {
      expect(((await call('put').send(body).expect(422)).body as Json).code, JSON.stringify(body)).toBe('FA299');
    }
  });
});
