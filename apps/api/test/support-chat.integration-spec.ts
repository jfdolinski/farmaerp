// Chat de suporte (Suri Equipe ↔ Plataforma) contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createHash, randomBytes, randomInt } from 'node:crypto';
import { existsSync, mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Writable } from 'node:stream';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { v7 as uuidv7 } from 'uuid';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { SupportFilesService } from './../src/support/support.controller.js';
import { supportFilePath } from './../src/support/support-files.js';

const PASSWORD = 'farmaerp-dev-123';
// No seed, o administrador também administra a plataforma: aqui ele faz os dois lados da conversa.
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

const codeOf = (response: { body: unknown }) => (response.body as Json).code as string;

describe('chat de suporte contra o banco real', () => {
  let app: INestApplication<App>;
  let dir: string;
  let conversationId: string;
  const previousDir = process.env.SUPPORT_FILES_DIR;
  const sessions = new Map<string, string>();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const attach = (path: string, body: Buffer, type: string, email = ADMIN) => call('put', path, email).set('Content-Type', type).send(body);

  beforeAll(async () => {
    dir = mkdtempSync(join(tmpdir(), 'support-'));
    process.env.SUPPORT_FILES_DIR = dir;
    const destination = new Writable({ write: (_chunk: Buffer, _encoding, callback) => callback() });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger)
      .useValue(new AppLogger(createPinoLogger(destination)))
      .compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER]) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp()).send({ email, password: PASSWORD }).expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
    rmSync(dir, { recursive: true, force: true });
    if (previousDir === undefined) delete process.env.SUPPORT_FILES_DIR;
    else process.env.SUPPORT_FILES_DIR = previousDir;
  });

  it('sem a permissão o app não conversa; quem não é da plataforma não vê a fila', async () => {
    expect(codeOf(await call('get', '/staff-app/support', MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/staff-app/support/unread', MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/staff-app/support/messages', MANAGER).send({ id: uuidv7(), body: 'oi' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/platform/support/queue', MANAGER).expect(403))).toBe('FA002');
    await request(app.getHttpServer()).get('/staff-app/support').expect(401);
  });

  it('texto com emoji vai e volta; a fila mostra a conversa; o atendente pega e responde', async () => {
    const id = uuidv7();
    const sent = (await call('post', '/staff-app/support/messages').send({ id, body: 'A impressora parou 🖨️😩' }).expect(200)).body as Json;
    expect(sent).toMatchObject({ id, kind: 'text', body: 'A impressora parou 🖨️😩', fromSupport: false, file: null });
    // Repetir o envio (rede ruim) devolve a mesma mensagem.
    expect((await call('post', '/staff-app/support/messages').send({ id, body: 'A impressora parou 🖨️😩' }).expect(200)).body).toEqual(sent);
    expect(codeOf(await call('post', '/staff-app/support/messages').send({ id: uuidv7(), body: '   ' }).expect(400))).toBe('FA593');
    expect(codeOf(await call('post', '/staff-app/support/messages').send({ id: 'x', body: 'oi' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/staff-app/support?after=abc').expect(422))).toBe('FA005');

    const queue = (await call('get', '/platform/support/queue').expect(200)).body as Json[];
    const item = queue.find((entry) => entry.preview === 'A impressora parou 🖨️😩') as Json;
    expect(item).toMatchObject({ unread: expect.any(Number), groupName: expect.any(String), userName: expect.any(String) });
    conversationId = item.id as string;

    await call('post', `/platform/support/conversations/${conversationId}/release`).expect(200);
    expect(codeOf(await call('post', `/platform/support/conversations/${conversationId}/messages`).send({ id: uuidv7(), body: 'Olá' }).expect(409))).toBe('FA598');
    await call('post', `/platform/support/conversations/${conversationId}/take`).expect(200);
    const answer = (await call('post', `/platform/support/conversations/${conversationId}/messages`).send({ id: uuidv7(), body: 'Já vamos ver 👍' }).expect(200)).body as Json;
    expect(answer).toMatchObject({ fromSupport: true, body: 'Já vamos ver 👍' });

    expect(((await call('get', '/staff-app/support/unread').expect(200)).body as Json).unread).toBeGreaterThanOrEqual(1);
    const chat = (await call('get', `/staff-app/support?after=${sent.seq}&read=1`).expect(200)).body as Json;
    expect(chat.status).toBe('attending');
    expect((chat.messages as Json[]).map((message) => message.id)).toContain(answer.id);
    expect(((await call('get', '/staff-app/support/unread').expect(200)).body as Json).unread).toBe(0);
    const seen = (await call('get', `/platform/support/conversations/${conversationId}?read=1`).expect(200)).body as Json;
    expect(seen).toMatchObject({ mine: true, status: 'attending', userReadSeq: answer.seq });
    expect((seen.events as Json[]).map((event) => event.event)).toContain('taken');
    expect(codeOf(await call('get', `/platform/support/conversations/${uuidv7()}`).expect(404))).toBe('FA006');
  });

  it('anexo: o arquivo fica em disco, baixa inteiro ou em trechos, e só para quem participa', async () => {
    const image = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), randomBytes(3000)]);
    const id = uuidv7();
    const sent = (await attach(`/staff-app/support/messages/${id}/file?kind=image`, image, 'image/jpeg').expect(200)).body as Json;
    expect(sent).toMatchObject({ id, kind: 'image', file: { mime: 'image/jpeg', size: image.length, expired: false } });
    expect(existsSync(supportFilePath(dir, id))).toBe(true);
    // Envio repetido não troca o arquivo nem duplica a mensagem; nada fica na pasta temporária.
    expect((await attach(`/staff-app/support/messages/${id}/file?kind=image`, image, 'image/jpeg').expect(200)).body).toEqual(sent);
    expect(readdirSync(join(dir, 'tmp'))).toEqual([]);

    const whole = await call('get', `/staff-app/support/messages/${id}/file`).buffer(true).parse((res, done) => {
      const chunks: Buffer[] = [];
      res.on('data', (chunk: Buffer) => chunks.push(chunk));
      res.on('end', () => done(null, Buffer.concat(chunks)));
    }).expect(200);
    expect(whole.headers['content-type']).toBe('image/jpeg');
    expect(createHash('sha256').update(whole.body as Buffer).digest('hex')).toBe(createHash('sha256').update(image).digest('hex'));
    const part = await call('get', `/platform/support/messages/${id}/file`).set('Range', 'bytes=0-99').expect(206);
    expect(part.headers['content-range']).toBe(`bytes 0-99/${image.length}`);
    expect(codeOf(await call('get', `/staff-app/support/messages/${id}/file`, MANAGER).expect(404))).toBe('FA006');

    // Áudio pelo atendente, com a duração.
    const audioId = uuidv7();
    const audio = (await attach(`/platform/support/conversations/${conversationId}/messages/${audioId}/file?kind=audio&duration=7`, randomBytes(800), 'audio/webm').expect(200)).body as Json;
    expect(audio).toMatchObject({ fromSupport: true, kind: 'audio', file: { mime: 'audio/webm', durationSeconds: 7 } });

    // Recusas: tipo não aceito, tipo trocado, áudio longo demais, quem não pode.
    expect(codeOf(await attach(`/staff-app/support/messages/${uuidv7()}/file?kind=image`, image, 'application/pdf').expect(415))).toBe('FA594');
    expect(codeOf(await attach(`/staff-app/support/messages/${uuidv7()}/file?kind=sticker`, image, 'image/jpeg').expect(415))).toBe('FA594');
    expect(codeOf(await attach(`/staff-app/support/messages/${uuidv7()}/file?kind=audio&duration=301`, image, 'audio/mp4').expect(413))).toBe('FA595');
    expect(codeOf(await attach(`/staff-app/support/messages/${uuidv7()}/file?kind=image`, image, 'image/jpeg', MANAGER).expect(403))).toBe('FA002');
    expect(readdirSync(join(dir, 'tmp'))).toEqual([]);
  });

  it('sem pasta de arquivos o anexo é recusado com aviso, e o texto continua', async () => {
    delete process.env.SUPPORT_FILES_DIR;
    try {
      // Sem variável e sem o volume padrão montado.
      if (!existsSync('/data/support')) {
        expect(codeOf(await attach(`/staff-app/support/messages/${uuidv7()}/file?kind=image`, randomBytes(100), 'image/png').expect(503))).toBe('FA599');
      }
      await call('post', '/staff-app/support/messages').send({ id: uuidv7(), body: 'Só texto' }).expect(200);
    } finally {
      process.env.SUPPORT_FILES_DIR = dir;
    }
  });

  it('a rotina tira do disco o anexo com mais de 10 dias e a mensagem fica como expirada', async () => {
    const id = uuidv7();
    await attach(`/staff-app/support/messages/${id}/file?kind=video`, randomBytes(2000), 'video/mp4').expect(200);
    const worker = app.get(SupportFilesService);
    await worker.tick();
    expect(existsSync(supportFilePath(dir, id))).toBe(true);

    // Envelhece a mensagem direto no banco (a data de envio não muda pelas funções).
    const owner = new pg.Client({
      host: process.env.DB_HOST ?? '127.0.0.1',
      port: Number(process.env.DB_PORT ?? 5432),
      user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD,
      database: 'farmaerp_integration',
    });
    await owner.connect();
    try {
      await owner.query('ALTER TABLE support_message DISABLE TRIGGER block_immutable_columns');
      await owner.query("UPDATE support_message SET sent_at = now() - interval '11 days' WHERE id = $1", [id]);
      await owner.query('ALTER TABLE support_message ENABLE TRIGGER block_immutable_columns');
    } finally {
      await owner.end();
    }
    expect(await worker.tick()).toBeGreaterThanOrEqual(1);
    expect(existsSync(supportFilePath(dir, id))).toBe(false);
    expect(codeOf(await call('get', `/staff-app/support/messages/${id}/file`).expect(410))).toBe('FA596');
    const chat = (await call('get', '/staff-app/support').expect(200)).body as Json;
    expect((chat.messages as Json[]).find((message) => message.id === id)).toMatchObject({ file: { expired: true } });
  });

  it('encerrar e reabrir pela pessoa', async () => {
    await call('post', `/platform/support/conversations/${conversationId}/close`).expect(200);
    expect(((await call('get', '/staff-app/support').expect(200)).body as Json).status).toBe('closed');
    await call('post', '/staff-app/support/messages').send({ id: uuidv7(), body: 'Ainda não resolveu' }).expect(200);
    expect(((await call('get', '/staff-app/support').expect(200)).body as Json).status).toBe('waiting');
  });
});
