// Consultas lentas: a API conta a requisição que passa do limite e a plataforma lê só números.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { DatabaseService } from './../src/database.service.js';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('consultas lentas contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (path: string, email: string) =>
    request(app.getHttpServer()).get(path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const today = new Date().toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
  const board = async () => (await call(`/platform/slow-requests?from=${today}&to=${today}`, 'admin@farmaerp.test').expect(200)).body as Json;
  /** A contagem é gravada depois da resposta: espera ela chegar. */
  const waitFor = async (check: (routes: Json[]) => boolean) => {
    for (let i = 0; i < 40; i += 1) {
      const routes = (await board()).routes as Json[];
      if (check(routes)) return routes;
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    return (await board()).routes as Json[];
  };

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of ['admin@farmaerp.test', 'gerente@farmaerp.test']) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
        .send({ email, password: 'farmaerp-dev-123' }).expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    process.env.SLOW_REQUEST_MS = '0';
    // Nenhuma contagem pendente antes de fechar a conexão.
    await new Promise((resolve) => setTimeout(resolve, 200));
    await app.close();
  });

  it('desligada (limite 0), nada é contado', async () => {
    process.env.SLOW_REQUEST_MS = '0';
    await call('/admin/branches', 'admin@farmaerp.test').expect(200);
    await new Promise((resolve) => setTimeout(resolve, 200));
    expect((await board()).routes).toEqual([]);
  });

  it('conta pelo modelo da rota, sem o identificador nem os parâmetros', async () => {
    // Com o limite em 1 ms toda requisição é "lenta".
    process.env.SLOW_REQUEST_MS = '1';
    await call('/admin/products/019a0000-0000-7000-8000-000000000027/pricing', 'admin@farmaerp.test').expect(200);
    await call('/admin/products?q=DIPIRONA', 'admin@farmaerp.test').expect(200);
    await call('/admin/products?q=DIPIRONA', 'admin@farmaerp.test').expect(200);
    process.env.SLOW_REQUEST_MS = '0';
    const routes = await waitFor((found) => found.some((row) => row.route === '/admin/products' && row.requests === 2));
    expect(routes.find((row) => row.route === '/admin/products')).toMatchObject({ method: 'GET', requests: 2, clients: 1, days: 1 });
    expect(routes.find((row) => row.route === '/admin/products/:id/pricing')).toMatchObject({ method: 'GET', requests: 1 });
    const text = JSON.stringify(await board());
    expect(text).not.toContain('019a0000-0000-7000-8000-000000000027');
    expect(text).not.toContain('DIPIRONA');
    const stored = await app.get(DatabaseService).withContext(
      async (client) => (await client.query<{ n: number }>('SELECT count(*)::int AS n FROM slow_request')).rows[0].n, { worker: 'mail' });
    // A aplicação não lê a tabela direto.
    expect(stored).toBe(0);
  });

  it('só o administrador da plataforma lê; datas inválidas são recusadas', async () => {
    expect(((await call(`/platform/slow-requests?from=${today}&to=${today}`, 'gerente@farmaerp.test').expect(403)).body as Json).code).toBe('FA002');
    expect(((await call('/platform/slow-requests?from=ontem&to=hoje', 'admin@farmaerp.test').expect(422)).body as Json).code).toBe('FA005');
  });
});
