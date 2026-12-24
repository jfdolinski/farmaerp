// Monitoramento das rotinas (Plataforma › Rotinas) contra o banco real: a tela, "Executar agora" e o
// registro das rodadas das rotinas contínuas.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppError } from './../src/observability/app-error.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { countRoutine, failRoutine, RoutineLog } from './../src/routines/routine-log.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('rotinas da plataforma contra o banco real', () => {
  let app: INestApplication<App>;
  let routines: RoutineLog;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const previous = { ...process.env };
  const call = (method: 'get' | 'post', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const lastRun = async (code: string) => ((await call('get', `/platform/routines?routine=${code}`).expect(200)).body as Json).runs[0] as Json;
  const runsOf = async (code: string) => ((await call('get', `/platform/routines?routine=${code}`).expect(200)).body as Json).runs.length as number;

  beforeAll(async () => {
    // As rotinas de verdade ficam desligadas: cada teste cadastra o trabalho que quer ver.
    for (const name of ['ABC_WORKER', 'HABITS_WORKER', 'EXPENSE_WORKER', 'SUPPORT_WORKER', 'MAIL_WORKER', 'CATALOG_WORKER', 'ROUTINES_WORKER']) process.env[name] = 'off';
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(new Writable({ write: (_c, _e, cb) => cb() })))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    routines = app.get(RoutineLog);
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
    process.env = previous;
  });

  it('a tela lista as rotinas: as de manutenção de madrugada e as filas contínuas; só o administrador da plataforma', async () => {
    const board = (await call('get', '/platform/routines').expect(200)).body as Json;
    const daily = (board.routines as Json[]).filter((r) => r.kind === 'daily' && !String(r.code).startsWith('t_'));
    expect(daily.map((r) => [r.code, r.run_at])).toEqual([
      ['catalog_products', '02:00'], ['catalog_images', '02:20'], ['catalog_fiscal_tables', '02:40'], ['customer_abc', '03:00'],
      ['pdv_habits', '03:10'], ['scheduled_expenses', '03:20'], ['support_files', '03:30'], ['signup_purge', '03:40'], ['whatsapp_notices', '03:50'], ['sales_goals', '04:00'], ['weather', '04:30'], ['accountant_xml', '04:40'],
    ]);
    expect((board.routines as Json[]).filter((r) => r.kind === 'continuous' && !String(r.code).startsWith('t_'))).toHaveLength(20);
    expect(codeOf(await call('get', '/platform/routines', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/platform/routines/pdv_habits/run', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/platform/routines?from=ontem').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/platform/routines?status=x1').expect(422))).toBe('FA005');
  });

  it('"Executar agora" roda em segundo plano e registra quando fez, a origem e os números', async () => {
    // Rotina que esta API não roda (desligada aqui) e código que não existe.
    expect(codeOf(await call('post', '/platform/routines/customer_abc/run').expect(404))).toBe('FA006');
    expect(codeOf(await call('post', '/platform/routines/NAO/run').expect(422))).toBe('FA005');
    let release: () => void = () => undefined;
    const waiting = new Promise<void>((resolve) => { release = resolve; });
    routines.register('pdv_habits', async () => {
      countRoutine({ read: 3 });
      await waiting;
      return { changed: 2 };
    });
    expect((await call('post', '/platform/routines/pdv_habits/run').expect(202)).body).toEqual({ started: true });
    expect(await lastRun('pdv_habits')).toMatchObject({ status: 'running', trigger: 'manual', finished_at: null });
    // Rodando: o segundo pedido é recusado.
    expect(codeOf(await call('post', '/platform/routines/pdv_habits/run').expect(409))).toBe('FA008');
    release();
    await routines.lastManual;
    const run = await lastRun('pdv_habits');
    expect(run).toMatchObject({ code: 'pdv_habits', kind: 'daily', status: 'ok', trigger: 'manual', read_count: 3, changed_count: 2, failed_count: null, error_code: null, message: null });
    expect(new Date(run.finished_at).getTime()).toBeGreaterThanOrEqual(new Date(run.started_at).getTime());
    const board = (await call('get', '/platform/routines').expect(200)).body as Json;
    expect((board.routines as Json[]).find((r) => r.code === 'pdv_habits')).toMatchObject({ done_today: true, late: false });
  });

  it('a falha fica registrada com o código e o motivo, sem dado pessoal', async () => {
    routines.register('support_files', async () => {
      throw new Error('550 caixa de fulano@exemplo.com.br recusou; CPF 123.456.789-09');
    });
    await call('post', '/platform/routines/support_files/run').expect(202);
    await routines.lastManual;
    const thrown = await lastRun('support_files');
    expect(thrown).toMatchObject({ status: 'failed', trigger: 'manual', error_code: null });
    expect(thrown.message).toBe('550 caixa de [protegido] recusou; CPF [protegido]');
    // A rotina que não lança avisa a falha (com o código do catálogo) e os números continuam.
    routines.register('support_files', async () => {
      countRoutine({ read: 5, changed: 1 });
      failRoutine(new AppError('FA001'));
    });
    await call('post', '/platform/routines/support_files/run').expect(202);
    await routines.lastManual;
    expect(await lastRun('support_files')).toMatchObject({ status: 'failed', error_code: 'FA001', read_count: 5, changed_count: 1 });
  });

  it('rotina contínua: só a rodada que fez alguma coisa ou falhou vira linha; a parada deixa o sinal de vida', async () => {
    const before = await runsOf('push');
    expect(await routines.track('push', async () => 0, (n) => ({ changed: n }))).toBe(0);
    expect(await runsOf('push')).toBe(before);
    const board = (await call('get', '/platform/routines').expect(200)).body as Json;
    expect((board.routines as Json[]).find((r) => r.code === 'push')).toMatchObject({ kind: 'continuous', silent: false });
    expect(await routines.track('push', async () => 4, (n) => ({ changed: n }))).toBe(4);
    expect(await lastRun('push')).toMatchObject({ status: 'ok', trigger: 'schedule', changed_count: 4 });
    await routines.track('push', async () => {
      countRoutine({ failed: 2 });
      failRoutine(new AppError('FA001'));
      return 0;
    }, (n) => ({ changed: n }));
    expect(await lastRun('push')).toMatchObject({ status: 'failed', error_code: 'FA001', changed_count: 0, failed_count: 2 });
    expect(await runsOf('push')).toBe(before + 2);
  });
});
