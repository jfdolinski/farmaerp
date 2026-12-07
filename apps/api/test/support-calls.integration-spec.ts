// Chamadas de áudio e vídeo do suporte contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { v7 as uuidv7 } from 'uuid';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
// No seed, o administrador também administra a plataforma: aqui ele faz os dois lados da chamada.
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

const codeOf = (response: { body: unknown }) => (response.body as Json).code as string;

describe('chamadas do suporte contra o banco real', () => {
  let app: INestApplication<App>;
  let conversationId: string;
  let logged = '';
  const previous = { stun: process.env.STUN_URLS, turn: process.env.TURN_URLS, secret: process.env.TURN_SECRET };
  const sessions = new Map<string, string>();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);

  beforeAll(async () => {
    process.env.STUN_URLS = 'off';
    process.env.TURN_URLS = 'turn:turn.exemplo.test:3478';
    process.env.TURN_SECRET = 'segredo-do-servidor-de-apoio';
    const destination = new Writable({
      write: (chunk: Buffer, _encoding, callback) => {
        logged += chunk.toString();
        callback();
      },
    });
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
    const preview = `Preciso falar por chamada ${randomBytes(4).toString('hex')}`;
    await call('post', '/staff-app/support/messages').send({ id: uuidv7(), body: preview }).expect(200);
    const queue = (await call('get', '/platform/support/queue').expect(200)).body as Json[];
    conversationId = (queue.find((entry) => entry.preview === preview) as Json).id as string;
  });

  afterAll(async () => {
    await app.close();
    const restore = (name: string, value: string | undefined) => {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    };
    restore('STUN_URLS', previous.stun);
    restore('TURN_URLS', previous.turn);
    restore('TURN_SECRET', previous.secret);
  });

  it('sem a permissão ou sem sessão não há chamada; fora do atendimento também não', async () => {
    await request(app.getHttpServer()).get('/staff-app/support/call').expect(401);
    await request(app.getHttpServer()).get('/platform/support/call').expect(401);
    expect(codeOf(await call('get', '/staff-app/support/call', MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/platform/support/call', MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/staff-app/support/calls', MANAGER).send({ id: uuidv7(), kind: 'audio' }).expect(403))).toBe('FA002');

    await call('post', `/platform/support/conversations/${conversationId}/release`).expect(200);
    expect(codeOf(await call('post', '/staff-app/support/calls').send({ id: uuidv7(), kind: 'audio' }).expect(409))).toBe('FA246');
    expect(codeOf(await call('post', `/platform/support/conversations/${conversationId}/calls`).send({ id: uuidv7(), kind: 'video' }).expect(409))).toBe('FA246');
    await call('post', `/platform/support/conversations/${conversationId}/take`).expect(200);
    expect(codeOf(await call('post', '/staff-app/support/calls').send({ id: 'x', kind: 'audio' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/staff-app/support/calls').send({ id: uuidv7(), kind: 'fax' }).expect(422))).toBe('FA005');
    expect(((await call('get', '/staff-app/support/call').expect(200)).body as Json).call).toBeNull();
  });

  it('a pessoa liga pelo app, o atendente atende, os recados de conexão passam e a chamada fica na conversa', async () => {
    const id = uuidv7();
    const started = (await call('post', '/staff-app/support/calls').send({ id, kind: 'video' }).expect(200)).body as Json;
    expect(started.call).toMatchObject({ id, kind: 'video', status: 'ringing', fromSupport: false });
    // Os servidores de apoio vêm com senha temporária; o segredo não sai da API.
    expect(started.iceServers).toEqual([{ urls: ['turn:turn.exemplo.test:3478'], username: expect.stringMatching(/^\d+:suri$/), credential: expect.any(String) }]);
    expect(JSON.stringify(started)).not.toContain('segredo-do-servidor-de-apoio');
    expect(codeOf(await call('post', '/staff-app/support/calls').send({ id: uuidv7(), kind: 'audio' }).expect(409))).toBe('FA247');

    expect(((await call('get', '/platform/support/call').expect(200)).body as Json).call).toMatchObject({ id, status: 'ringing' });
    expect(codeOf(await call('post', `/staff-app/support/calls/${id}/signals`).send({ kind: 'offer', payload: 'v=0' }).expect(409))).toBe('FA248');
    expect(codeOf(await call('post', `/staff-app/support/calls/${id}/answer`).send({ accept: true }).expect(403))).toBe('FA002');

    const answered = (await call('post', `/platform/support/calls/${id}/answer`).send({ accept: true }).expect(200)).body as Json;
    expect(answered.call.status).toBe('active');
    expect(answered.iceServers).toHaveLength(1);

    const sdp = `v=0 oferta sigilosa ${randomBytes(4).toString('hex')}`;
    const offer = (await call('post', `/staff-app/support/calls/${id}/signals`).send({ kind: 'offer', payload: sdp }).expect(200)).body as Json;
    expect(offer.seq).toEqual(expect.any(Number));
    await call('post', `/staff-app/support/calls/${id}/signals`).send({ kind: 'candidate', payload: '{"candidate":"a"}' }).expect(200);
    const seen = (await call('get', `/platform/support/calls/${id}`).expect(200)).body as Json;
    expect((seen.signals as Json[]).map((signal) => [signal.kind, signal.payload])).toEqual([['offer', sdp], ['candidate', '{"candidate":"a"}']]);
    const rest = (await call('get', `/platform/support/calls/${id}?after=${offer.seq}`).expect(200)).body as Json;
    expect((rest.signals as Json[]).map((signal) => signal.kind)).toEqual(['candidate']);
    expect(((await call('get', `/staff-app/support/calls/${id}`).expect(200)).body as Json).signals).toEqual([]);
    await call('post', `/platform/support/calls/${id}/signals`).send({ kind: 'answer', payload: 'v=0 resposta' }).expect(200);
    expect((((await call('get', `/staff-app/support/calls/${id}`).expect(200)).body as Json).signals as Json[]).map((signal) => signal.kind)).toEqual(['answer']);

    expect(codeOf(await call('post', `/platform/support/calls/${id}/signals`).send({ kind: 'fofoca', payload: 'x' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/platform/support/calls/${id}/signals`).send({ kind: 'candidate', payload: 'x'.repeat(20_001) }).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/platform/support/calls/${id}?after=abc`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/platform/support/calls/${uuidv7()}`).expect(404))).toBe('FA006');

    expect(((await call('post', `/platform/support/calls/${id}/end`).expect(200)).body as Json).call.status).toBe('ended');
    expect(((await call('post', `/staff-app/support/calls/${id}/end`).expect(200)).body as Json).call.status).toBe('ended');
    expect(((await call('get', '/staff-app/support/call').expect(200)).body as Json).call).toBeNull();
    const chat = (await call('get', '/staff-app/support?read=1').expect(200)).body as Json;
    expect((chat.messages as Json[]).at(-1)).toMatchObject({ kind: 'text', fromSupport: false, body: expect.stringMatching(/^🎥 Chamada de vídeo · \d+:\d{2}$/) });
    // O recado de conexão não vai para o log.
    expect(logged).not.toContain(sdp);
  });

  it('o atendente liga pela Plataforma e a pessoa recusa', async () => {
    const id = uuidv7();
    const started = (await call('post', `/platform/support/conversations/${conversationId}/calls`).send({ id, kind: 'audio' }).expect(200)).body as Json;
    expect(started.call).toMatchObject({ id, status: 'ringing', fromSupport: true });
    expect(((await call('get', '/staff-app/support/call').expect(200)).body as Json).call).toMatchObject({ id });
    expect(((await call('post', `/staff-app/support/calls/${id}/answer`).send({ accept: false }).expect(200)).body as Json).call.status).toBe('declined');
    expect(codeOf(await call('post', `/staff-app/support/calls/${id}/answer`).send({ accept: true }).expect(409))).toBe('FA248');
    const chat = (await call('get', '/staff-app/support?read=1').expect(200)).body as Json;
    expect((chat.messages as Json[]).at(-1)).toMatchObject({ fromSupport: true, body: '📞 Chamada de áudio recusada' });
  });
});
