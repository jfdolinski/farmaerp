// Uso do sistema pela API contra o banco real, com o seed de desenvolvimento.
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

describe('uso do sistema contra o banco real', () => {
  let app: INestApplication<App>;
  let session = '';
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;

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

  const post = (body: Json) =>
    request(app.getHttpServer()).post('/screen-usage').set('X-Forwarded-For', ip).set('Authorization', `Bearer ${session}`).send(body);

  it('conta a tela e a aba; caminho com registro é recusado', async () => {
    await post({ screen: '/vendas' }).expect(204);
    await post({ screen: '/vendas/[id]', tab: 'itens' }).expect(204);
    await post({ app: 'staff', screen: 'inicio' }).expect(204);
    for (const body of [{ screen: '/vendas/123' }, { app: 'pdv', screen: 'caixa' }, { screen: '/vendas', tab: 'Aba 1' }, { screen: 5 }, {}, { screen: `/${'a'.repeat(200)}` }]) {
      expect(((await post(body).expect(422)).body as Json).code, JSON.stringify(body)).toBe('FA434');
    }
    await request(app.getHttpServer()).post('/screen-usage').set('X-Forwarded-For', ip).send({ screen: '/vendas' }).expect(401);
  });

  it('o quadro é só do administrador da plataforma', async () => {
    const read = (query: string) =>
      request(app.getHttpServer()).get(`/platform/screen-usage?${query}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${session}`);
    expect(((await read('from=2025-01-01&to=2025-01-31').expect(403)).body as Json).code).toBe('FA002');
    expect(((await read('from=ontem&to=2025-01-31').expect(422)).body as Json).code).toBe('FA005');
  });
});
