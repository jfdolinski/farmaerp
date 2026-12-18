// Mesclagem de cadastros pela API contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('mesclagem de cadastros contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  beforeAll(async () => {
    const destination = new Writable({ write(_chunk: Buffer, _encoding, callback) { callback(); } });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('lista, mostra a prévia e junta dois grupos de preço; escolha inválida e sem permissão dão o código certo', async () => {
    const name = `Grupo Mescla ${randomInt(1e6)}`;
    const keep = ((await call('post', '/admin/product-groups').send({ kind: 'pricing', name }).expect(201)).body as Json).id as string;
    const gone = ((await call('post', '/admin/product-groups').send({ kind: 'pricing', name: `${name} repetido` }).expect(201)).body as Json).id as string;
    const options = (await call('get', '/admin/registry-merge/options?tipo=pricing').expect(200)).body as Json[];
    expect(options.filter((o) => [keep, gone].includes(o.id as string))).toHaveLength(2);

    const choice = { kind: 'pricing', keep, remove: [gone] };
    expect((await call('post', '/admin/registry-merge/preview').send(choice).expect(201)).body).toMatchObject({ kept: name.toUpperCase(), products: 0 });
    expect((await call('post', '/admin/registry-merge').send(choice).expect(201)).body).toMatchObject({ kept: name.toUpperCase() });
    const after = (await call('get', '/admin/registry-merge/options?tipo=pricing').expect(200)).body as Json[];
    expect(after.some((o) => o.id === gone)).toBe(false);
    const history = (await call('get', '/admin/registry-merge/history').expect(200)).body as Json[];
    expect(history[0]).toMatchObject({ kind: 'pricing', kept_name: name.toUpperCase() });

    for (const body of [{ ...choice, kind: 'planeta' }, { ...choice, remove: [] }, { ...choice, remove: [keep] }, { ...choice, keep: 7 }]) {
      expect(codeOf(await call('post', '/admin/registry-merge/preview').send(body).expect(422)), JSON.stringify(body)).toBe('FA300');
    }
    expect(codeOf(await call('get', '/admin/registry-merge/options?tipo=pricing', OPERATOR).expect(403))).toBe('FA002');
  });
});
