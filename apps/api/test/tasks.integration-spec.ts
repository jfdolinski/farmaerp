// Controle de tarefas contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { TasksService } from './../src/tasks/tasks.controller.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

const codeOf = (response: { body: unknown }) => (response.body as Json).code as string;

describe('tarefas contra o banco real', () => {
  let app: INestApplication<App>;
  let dir: string;
  let routineId: string;
  let routine: Json;
  let taskId: string;
  const previousDir = process.env.TASK_FILES_DIR;
  const title = `Conferir geladeira ${randomBytes(4).toString('hex')}`;
  const sessions = new Map<string, string>();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const mine = async (email = ADMIN) => (await call('get', '/tasks/mine', email).expect(200)).body as Json;
  const photo = Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47]), randomBytes(2000)]);

  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), 'suri-tasks-'));
    process.env.TASK_FILES_DIR = dir;
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp()).send({ email, password: PASSWORD }).expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    // A rotina de teste para de gerar tarefas.
    if (routineId) await call('post', `/admin/task-routines/${routineId}`).send({ ...routine, isActive: false });
    await app.close();
    await rm(dir, { recursive: true, force: true });
    if (previousDir === undefined) delete process.env.TASK_FILES_DIR;
    else process.env.TASK_FILES_DIR = previousDir;
  });

  it('a rotina é cadastrada por quem tem a permissão, com os dados conferidos', async () => {
    await request(app.getHttpServer()).get('/admin/task-routines').expect(401);
    await request(app.getHttpServer()).get('/tasks/mine').expect(401);
    const form = (await call('get', '/admin/task-routines').expect(200)).body as Json;
    const role = (form.roles as Json[]).find((entry) => entry.name === 'ADMINISTRADOR') as Json;
    expect((form.branches as Json[]).some((entry) => entry.id === CENTRO)).toBe(true);
    routine = {
      title, description: 'Anotar a temperatura e fotografar o termômetro.', roles: [role.id], branches: [CENTRO],
      frequencyUnit: 'minute', frequencyInterval: 1, startTime: '00:00', weekdays: [], startsOn: '2026-01-01',
      startTolerance: 30, duration: 60, points: 10, photoRequired: true,
      items: [{ label: 'Porta fechada', kind: 'check', required: true }, { label: 'Temperatura', kind: 'number', required: true }, { label: 'Recado', kind: 'text' }],
    };
    expect(codeOf(await call('post', '/admin/task-routines', OPERATOR).send(routine).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/task-routines').send({ ...routine, frequencyUnit: 'second' }).expect(422))).toBe('FA277');
    expect(codeOf(await call('post', '/admin/task-routines').send({ ...routine, roles: 'todos' }).expect(422))).toBe('FA277');
    routineId = ((await call('post', '/admin/task-routines').send(routine).expect(201)).body as Json).id as string;
    const saved = (((await call('get', '/admin/task-routines').expect(200)).body as Json).routines as Json[]).find((entry) => entry.id === routineId) as Json;
    expect(saved).toMatchObject({ title: title.toUpperCase(), points: 10, photo_required: true, is_active: true, can_edit: true });
    expect(saved.items).toHaveLength(3);
    routine.items = saved.items;
    await call('post', `/admin/task-routines/${routineId}`).send({ ...routine, points: 20 }).expect(200);
    routine.points = 20;
  });

  it('na hora marcada a tarefa nasce para quem tem o perfil na filial', async () => {
    const service = app.get(TasksService);
    // A rotina é de minuto em minuto: a primeira nasce na virada do minuto.
    const limit = Date.now() + 70_000;
    let task: Json | undefined;
    while (!task && Date.now() < limit) {
      await service.tick();
      task = ((await mine()).open as Json[]).find((entry) => entry.title === title.toUpperCase());
      if (!task) await new Promise((resolve) => setTimeout(resolve, 1500));
    }
    expect(task).toMatchObject({ status: 'pending', situation: 'pending', percent: 0, points: 20, branch_id: CENTRO });
    taskId = (task as Json).id as string;
    // O gerente não tem o perfil da rotina: não recebe a tarefa, mas acompanha a da filial dele.
    expect(((await mine(MANAGER)).open as Json[]).some((entry) => entry.id === taskId)).toBe(false);
    expect(codeOf(await call('post', `/tasks/${taskId}/start`, MANAGER).expect(403))).toBe('FA002');
    const board = (await call('get', `/admin/tasks?branch=${CENTRO}&status=open`, MANAGER).expect(200)).body as Json;
    expect((board.rows as Json[]).find((entry) => entry.id === taskId)).toMatchObject({ title: title.toUpperCase(), can_review: true });
    expect(board.summary.pending).toBeGreaterThan(0);
    expect(codeOf(await call('get', '/admin/tasks?from=ontem').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/tasks?status=x').expect(422))).toBe('FA005');
  }, 90_000);

  it('quem inicia preenche, anexa e só finaliza com os obrigatórios', async () => {
    const [check, temperature, message] = routine.items as Json[];
    expect(codeOf(await call('post', `/tasks/${taskId}/save`).send({ answers: {} }).expect(409))).toBe('FA278');
    const started = (await call('post', `/tasks/${taskId}/start`).expect(200)).body as Json;
    expect(started).toMatchObject({ id: taskId, status: 'in_progress', mine: true });
    expect(started.due_at).toBeTruthy();

    const saved = (await call('post', `/tasks/${taskId}/save`).send({ answers: { [check.id]: true }, note: 'Tudo certo.' }).expect(200)).body as Json;
    expect(saved.percent).toBeGreaterThan(0);
    expect(saved.percent).toBeLessThan(100);
    expect(codeOf(await call('post', `/tasks/${taskId}/save`).send({ answers: [] }).expect(422))).toBe('FA281');
    expect(codeOf(await call('post', `/tasks/${taskId}/finish`).send({ answers: { [check.id]: true } }).expect(422))).toBe('FA279');

    const send = (kind: string, type: string, email = ADMIN) => call('put', `/tasks/${taskId}/files?kind=${kind}`, email).set('Content-Type', type).send(photo);
    expect(codeOf(await send('photo', 'text/plain').expect(422))).toBe('FA280');
    expect(codeOf(await send('fax', 'image/png').expect(422))).toBe('FA280');
    expect(codeOf(await send('photo', 'video/mp4').expect(422))).toBe('FA280');
    await send('photo', 'image/png', MANAGER).expect((response) => expect([403, 409]).toContain(response.status));
    const fileId = ((await send('photo', 'image/png').expect(200)).body as Json).id as string;
    const extra = ((await send('photo', 'image/png').expect(200)).body as Json).id as string;
    await call('post', `/tasks/files/${extra}/remove`).expect(200);

    const downloaded = await call('get', `/tasks/files/${fileId}`).buffer(true).parse((response, callback) => {
      const chunks: Buffer[] = [];
      response.on('data', (chunk: Buffer) => chunks.push(chunk));
      response.on('end', () => callback(null, Buffer.concat(chunks)));
    }).expect(200);
    expect(downloaded.headers['content-type']).toBe('image/png');
    expect(downloaded.headers['x-content-type-options']).toBe('nosniff');
    expect((downloaded.body as Buffer).equals(photo)).toBe(true);
    // O gerente da filial vê o anexo; quem não tem o perfil nem acompanha, não.
    await call('get', `/tasks/files/${fileId}`, MANAGER).expect(200);
    await call('get', `/tasks/files/${fileId}`, OPERATOR).expect((response) => expect([403, 404]).toContain(response.status));
    await call('get', `/tasks/files/${extra}`).expect(404);

    const done = (await call('post', `/tasks/${taskId}/finish`).send({ answers: { [check.id]: true, [temperature.id]: 4.5 }, note: 'Tudo certo.' }).expect(200)).body as Json;
    // O item opcional sem resposta não impede de finalizar, mas conta no percentual.
    expect(done).toMatchObject({ status: 'done', percent: 75, finished_late: false });
    expect(message.required).toBe(false);
    expect(done.files).toHaveLength(1);
    const after = await mine();
    expect((after.done as Json[]).some((entry) => entry.id === taskId)).toBe(true);
    expect(codeOf(await send('photo', 'image/png').expect(409))).toBe('FA278');
  });

  it('o gerente avalia a tarefa finalizada e os pontos entram no ranking do mês', async () => {
    expect(codeOf(await call('post', `/admin/tasks/${taskId}/rate`).send({ rating: 5 }).expect(403))).toBe('FA292');
    expect(codeOf(await call('post', `/admin/tasks/${taskId}/rate`, OPERATOR).send({ rating: 5 }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/tasks/${taskId}/rate`, MANAGER).send({ rating: 'cinco' }).expect(422))).toBe('FA290');
    expect(codeOf(await call('post', `/admin/tasks/${taskId}/rate`, MANAGER).send({ rating: 9 }).expect(422))).toBe('FA290');
    const rated = (await call('post', `/admin/tasks/${taskId}/rate`, MANAGER).send({ rating: 4, comment: 'Faltou anotar o recado.' }).expect(200)).body as Json;
    // 20 pontos, no prazo, nota 4 de 5.
    expect(rated).toMatchObject({ rating: 4, rating_comment: 'FALTOU ANOTAR O RECADO.', score: 16 });
    const own = await mine();
    expect((own.done as Json[]).find((entry) => entry.id === taskId)).toMatchObject({ rating: 4, score: 16 });
    expect(Number(own.month.points)).toBeGreaterThanOrEqual(16);

    const ranking = (await call('get', `/tasks/ranking?branch=${CENTRO}`, MANAGER).expect(200)).body as Json;
    const row = (ranking.rows as Json[]).find((entry) => entry.name === 'ADMINISTRADOR') as Json;
    expect(row.done).toBeGreaterThanOrEqual(1);
    expect(Number(row.points)).toBeGreaterThanOrEqual(16);
    expect(ranking.month).toMatch(/^\d{4}-\d{2}$/);
    expect(codeOf(await call('get', '/tasks/ranking?month=dezembro', MANAGER).expect(422))).toBe('FA005');
    expect(ranking.detailed).toBe(true);
    expect(row.late).toBeGreaterThanOrEqual(0);
    // A equipe vê o ranking da filial, sem os atrasos e as notas dos colegas.
    const team = (await call('get', '/tasks/ranking', OPERATOR).expect(200)).body as Json;
    expect(team.detailed).toBe(false);
    const teamRow = (team.rows as Json[]).find((entry) => entry.name === 'ADMINISTRADOR') as Json;
    for (const hidden of ['on_time', 'late', 'rated', 'average_rating']) expect(teamRow).not.toHaveProperty(hidden);
    expect(teamRow.done).toBeGreaterThanOrEqual(1);
  });

  it('o gerente cancela com motivo a tarefa que ainda não foi finalizada', async () => {
    expect(codeOf(await call('post', `/admin/tasks/${taskId}/cancel`, MANAGER).send({ reason: 'Loja fechada para inventário.' }).expect(409))).toBe('FA278');
    // Depois de iniciada a anterior, a rotina gera a seguinte na próxima virada do minuto.
    const service = app.get(TasksService);
    const limit = Date.now() + 70_000;
    let next: Json | undefined;
    while (!next && Date.now() < limit) {
      await service.tick();
      next = ((await mine()).open as Json[]).find((entry) => entry.title === title.toUpperCase() && entry.id !== taskId);
      if (!next) await new Promise((resolve) => setTimeout(resolve, 1500));
    }
    expect(next).toBeTruthy();
    const nextId = (next as Json).id as string;
    expect(codeOf(await call('post', `/admin/tasks/${nextId}/cancel`, OPERATOR).send({ reason: 'Loja fechada para inventário.' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/tasks/${nextId}/cancel`, MANAGER).send({ reason: ' ' }).expect(422))).toBe('FA302');
    await call('post', `/admin/tasks/${nextId}/cancel`, MANAGER).send({ reason: 'Loja fechada para inventário.' }).expect(200);
    expect(((await mine()).open as Json[]).some((entry) => entry.id === nextId)).toBe(false);
    const board = (await call('get', `/admin/tasks?branch=${CENTRO}&status=cancelled`, MANAGER).expect(200)).body as Json;
    expect((board.rows as Json[]).find((entry) => entry.id === nextId)).toMatchObject({ status: 'cancelled', cancel_reason: 'LOJA FECHADA PARA INVENTÁRIO.' });
  }, 90_000);
});
