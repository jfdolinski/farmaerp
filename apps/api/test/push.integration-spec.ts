// Aviso com o app fechado contra o banco real: o serviço de mensagens é simulado.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { v7 as uuidv7 } from 'uuid';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { PushAccessError, type PushKind, type PushOutcome } from './../src/push/fcm.js';
import { PushSender, PushService } from './../src/push/push.controller.js';
import { RoutineLog } from './../src/routines/routine-log.js';

const PASSWORD = 'farmaerp-dev-123';
// No seed, o administrador também administra a plataforma: aqui ele faz os dois lados da conversa.
const ADMIN = 'admin@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

const codeOf = (response: { body: unknown }) => (response.body as Json).code as string;

class FakeSender {
  enabled = true;
  sent: { token: string; kind: PushKind }[] = [];
  answer: PushOutcome | 'throw' | 'refused-key' = 'sent';

  send(token: string, kind: PushKind): Promise<{ outcome: PushOutcome; status: number }> {
    this.sent.push({ token, kind });
    if (this.answer === 'refused-key') return Promise.reject(new PushAccessError(400));
    if (this.answer === 'throw') return Promise.reject(new Error('sem rede'));
    return Promise.resolve({ outcome: this.answer, status: this.answer === 'sent' ? 200 : 404 });
  }
}

describe('aviso ao celular contra o banco real', () => {
  let app: INestApplication<App>;
  let token: string;
  let conversationId: string;
  let logged = '';
  const sender = new FakeSender();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${token}`);
  const address = () => `endereco-de-aviso-${randomBytes(24).toString('hex')}`;
  const reply = (body: string) => call('post', `/platform/support/conversations/${conversationId}/messages`).send({ id: uuidv7(), body }).expect(200);
  const tick = () => app.get(PushService).tick();
  /** Faz os avisos pendentes voltarem a ser oferecidos já (sem esperar o intervalo entre tentativas). */
  async function makeDue(): Promise<void> {
    const owner = new pg.Client({
      host: process.env.DB_HOST ?? '127.0.0.1',
      port: Number(process.env.DB_PORT ?? 5432),
      user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD,
      database: 'farmaerp_integration',
    });
    await owner.connect();
    try {
      await owner.query("UPDATE push_notification SET next_attempt_at = now() - interval '1 second' WHERE status = 'pending'");
    } finally {
      await owner.end();
    }
  }

  beforeAll(async () => {
    const destination = new Writable({
      write: (chunk: Buffer, _encoding, callback) => {
        logged += chunk.toString();
        callback();
      },
    });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger)
      .useValue(new AppLogger(createPinoLogger(destination)))
      .overrideProvider(PushSender)
      .useValue(sender)
      .compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp()).send({ email: ADMIN, password: PASSWORD }).expect(200);
    token = (response.body as Json).token as string;

    const preview = `Preciso de ajuda ${randomBytes(4).toString('hex')}`;
    await call('post', '/staff-app/support/messages').send({ id: uuidv7(), body: preview }).expect(200);
    const queue = (await call('get', '/platform/support/queue').expect(200)).body as Json[];
    conversationId = (queue.find((entry) => entry.preview === preview) as Json).id as string;
    await call('post', `/platform/support/conversations/${conversationId}/take`).expect(200);
    // Esvazia o que outros testes deixaram na fila.
    sender.answer = 'sent';
    await tick();
    sender.sent = [];
  });

  afterAll(async () => {
    await app.close();
  });

  it('o aparelho só é registrado por quem entrou, com endereço válido', async () => {
    await request(app.getHttpServer()).post('/staff-app/push-device').send({ token: address() }).expect(401);
    await request(app.getHttpServer()).post('/staff-app/push-device/remove').expect(401);
    expect(codeOf(await call('post', '/staff-app/push-device').send({}).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/staff-app/push-device').send({ token: 'curto' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/staff-app/push-device').send({ token: 'x'.repeat(5000) }).expect(422))).toBe('FA005');
  });

  it('resposta do suporte chega ao aparelho registrado, uma vez só e sem o conteúdo', async () => {
    const device = address();
    await call('post', '/staff-app/push-device').send({ token: device }).expect(204);
    await call('post', '/staff-app/push-device').send({ token: device }).expect(204);
    await reply('Resposta sigilosa um');
    await reply('Resposta sigilosa dois');
    expect(await tick()).toBe(1);
    expect(sender.sent).toEqual([{ token: device, kind: 'support_message' }]);
    expect(await tick()).toBe(0);
    expect(sender.sent).toHaveLength(1);
  });

  it('falha de rede não perde o aviso e o log não leva o endereço', async () => {
    const device = address();
    await call('post', '/staff-app/push-device').send({ token: device }).expect(204);
    sender.sent = [];
    sender.answer = 'throw';
    await reply('Resposta com a rede fora');
    expect(await tick()).toBe(0);
    expect(sender.sent).toHaveLength(1);
    expect(logged).toContain('envio do aviso falhou');
    expect(logged).not.toContain(device);
    // O aviso continua na fila: não é oferecido de novo agora, só depois do intervalo.
    sender.answer = 'sent';
    expect(await tick()).toBe(0);
    await makeDue();
    expect(await tick()).toBe(1);
    expect(sender.sent).toEqual([{ token: device, kind: 'support_message' }, { token: device, kind: 'support_message' }]);
  });

  it('aviso que não saiu aparece em Plataforma › Rotinas, com o motivo', async () => {
    const lastRun = async () => {
      await app.get(RoutineLog).track('push', tick, (changed) => ({ changed }));
      return ((await call('get', '/platform/routines?routine=push').expect(200)).body as Json).runs[0] as Json;
    };
    await call('post', '/staff-app/push-device').send({ token: address() }).expect(204);
    sender.answer = 'refused-key';
    await reply('Resposta com a chave recusada');
    expect(await lastRun()).toMatchObject({
      status: 'failed', failed_count: 1, message: 'O Google recusou a chave do Firebase (401). Confira FCM_SERVICE_ACCOUNT na API.',
    });
    sender.answer = 'throw';
    await makeDue();
    expect(await lastRun()).toMatchObject({ status: 'failed', message: 'O serviço de avisos do Google não respondeu.' });
    sender.answer = 'rejected';
    await makeDue();
    expect(await lastRun()).toMatchObject({ status: 'failed', message: 'O Google recusou o aviso (404).' });
    // Aparelho que não existe mais conta como recusado, sem pedir atenção.
    sender.answer = 'invalid';
    await reply('Resposta para aparelho antigo');
    expect(await lastRun()).toMatchObject({ status: 'ok', changed_count: 0, failed_count: 1, message: null });
    sender.answer = 'sent';
  });

  it('endereço recusado pelo serviço de mensagens sai de uso; sair do app também desliga', async () => {
    const device = address();
    await call('post', '/staff-app/push-device').send({ token: device }).expect(204);
    sender.sent = [];
    sender.answer = 'invalid';
    await reply('Resposta para aparelho que não existe mais');
    expect(await tick()).toBe(0);
    expect(sender.sent).toEqual([{ token: device, kind: 'support_message' }]);
    sender.answer = 'sent';
    sender.sent = [];
    await reply('Resposta sem aparelho');
    expect(await tick()).toBe(0);
    expect(sender.sent).toEqual([]);

    // Lida a conversa antes de a rotina passar, o aviso é dispensado.
    await call('post', '/staff-app/push-device').send({ token: address() }).expect(204);
    await reply('Resposta lida antes do aviso');
    await call('get', '/staff-app/support?read=1').expect(200);
    expect(await tick()).toBe(0);
    expect(sender.sent).toEqual([]);

    const other = address();
    await call('post', '/staff-app/push-device').send({ token: other }).expect(204);
    await call('post', '/staff-app/push-device/remove').expect(204);
    await reply('Resposta depois de sair');
    expect(await tick()).toBe(0);
    expect(sender.sent).toEqual([]);
  });
});
