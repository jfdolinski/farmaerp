// Plaquinhas do orçamento pela API contra o banco real, com o seed de desenvolvimento.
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
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('plaquinhas do orçamento contra o banco real', () => {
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
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('cadastra uma faixa, lista, desliga e exclui; entrada inválida e sem permissão dão o código certo', async () => {
    const branch = ((await call('get', '/admin/branches').expect(200)).body as Json[])[0].id as string;
    const from = 5000 + randomInt(4000);
    expect((await call('post', '/admin/quote-cards').send({ branch_id: branch, from, to: from + 2, label: 'Azul' }).expect(201)).body)
      .toEqual({ created: 3 });
    expect((await call('post', '/admin/quote-cards').send({ branch_id: branch, from }).expect(201)).body).toEqual({ created: 0 });
    const list = (await call('get', `/admin/quote-cards?filial=${branch}`).expect(200)).body as Json[];
    const mine = list.filter((c) => c.number >= from && c.number <= from + 2);
    expect(mine.map((c) => [c.number, c.label, c.active])).toEqual([[from, 'Azul', true], [from + 1, 'Azul', true], [from + 2, 'Azul', true]]);

    await call('put', `/admin/quote-cards/${mine[0].id}`).send({ label: 'Verde', active: false }).expect(200);
    await call('put', `/admin/quote-cards/${mine[1].id}`).send({ label: 'Azul', delete: true }).expect(200);
    const after = ((await call('get', `/admin/quote-cards?filial=${branch}`).expect(200)).body as Json[])
      .filter((c) => c.number >= from && c.number <= from + 2);
    expect(after.map((c) => [c.number, c.label, c.active])).toEqual([[from, 'Verde', false], [from + 2, 'Azul', true]]);

    for (const body of [{ branch_id: branch, from: '1' }, { branch_id: branch, from: 1.5 }, { branch_id: branch, from: 1, to: 600 }]) {
      expect(codeOf(await call('post', '/admin/quote-cards').send(body).expect(422)), JSON.stringify(body)).toBe('FA298');
    }
    expect(codeOf(await call('put', `/admin/quote-cards/${mine[2].id}`).send({ active: 'sim' }).expect(422))).toBe('FA298');
    expect(codeOf(await call('get', '/admin/quote-cards?filial=nada').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/quote-cards?filial=${branch}`, OPERATOR).expect(403))).toBe('FA002');
  });

  it('marca perdida e na loja, confere e mostra o histórico', async () => {
    const branch = ((await call('get', '/admin/branches').expect(200)).body as Json[])[0].id as string;
    const from = 1000 + randomInt(3900);
    await call('post', '/admin/quote-cards').send({ branch_id: branch, from, to: from + 1 }).expect(201);
    const mine = async () => ((await call('get', `/admin/quote-cards?filial=${branch}`).expect(200)).body as Json[])
      .filter((c) => c.number === from || c.number === from + 1);
    const [first, second] = await mine();
    expect([first.state, second.state]).toEqual(['available', 'available']);

    await call('put', `/admin/quote-cards/${first.id}/condition`).send({ condition: 'lost', note: 'Cliente levou' }).expect(200);
    expect((await mine())[0]).toMatchObject({ state: 'lost', active: false, note: 'Cliente levou' });
    const preview = (await call('post', '/admin/quote-cards/check/preview').send({ branch_id: branch, numbers: [from] }).expect(200)).body as Json;
    expect(preview).toMatchObject({ present: 1, found: [from], unknown: [] });
    expect((preview.missing as Json[]).map((m) => m.number)).toContain(from + 1);
    expect((await call('post', '/admin/quote-cards/check').send({ branch_id: branch, numbers: [from], missing: [second.id] }).expect(200)).body)
      .toEqual({ checked: 1, lost: 1 });
    expect((await mine()).map((c) => c.state)).toEqual(['available', 'lost']);
    const history = (await call('get', `/admin/quote-cards/${first.id}/history`).expect(200)).body as Json[];
    expect(history.map((e) => e.kind)).toEqual(['found', 'lost', 'registered']);

    for (const body of [{ condition: 'sumiu' }, { condition: 1 }, { condition: 'lost', note: 'x'.repeat(201) }]) {
      expect(codeOf(await call('put', `/admin/quote-cards/${first.id}/condition`).send(body).expect(422)), JSON.stringify(body)).toBe('FA400');
    }
    for (const numbers of [undefined, [], ['1'], [0], [1.5]]) {
      expect(codeOf(await call('post', '/admin/quote-cards/check/preview').send({ branch_id: branch, numbers }).expect(422)), JSON.stringify(numbers)).toBe('FA411');
    }
    expect(codeOf(await call('put', `/admin/quote-cards/${first.id}/condition`, OPERATOR).send({ condition: 'lost' }).expect(403))).toBe('FA002');
  });
});
