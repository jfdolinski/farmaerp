// E-mail da filial contra o banco real, com servidores de e-mail falsos locais: salvar a conta,
// guardar a senha cifrada (que nunca volta) e testar a conexão. Nenhum servidor real é chamado.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { close, fakeImap, fakeSmtp, listen } from './fake-mail.js';

const ADMIN_EMAIL = 'admin@farmaerp.test';
const OPERATOR_EMAIL = 'operador@farmaerp.test';
const DEV_PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('E-mail da filial contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const logLines: string[] = [];
  const server = () => app.getHttpServer();
  const admin = (method: 'get' | 'post', path: string, email = ADMIN_EMAIL) =>
    request(server())[method](`/admin/mail/accounts${path}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const account = { user: 'loja.centro@farmaerp.test', pass: 'abcdefghijklmnop' };
  const smtp = fakeSmtp(account);
  const imap = fakeImap(account);
  let smtpPort = 0;
  let imapPort = 0;

  beforeAll(async () => {
    process.env.MAIL_TEST_PLAIN = '1';
    smtpPort = await listen(smtp.server);
    imapPort = await listen(imap.server);
    const logger = new AppLogger(createPinoLogger(new Writable({ write: (chunk, _e, cb) => { logLines.push(String(chunk)); cb(); } })));
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).overrideProvider(AppLogger).useValue(logger).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN_EMAIL, OPERATOR_EMAIL]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: DEV_PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    delete process.env.MAIL_TEST_PLAIN;
    await app.close();
    await close(smtp.server);
    await close(imap.server);
  });

  const settings = (extra: Json = {}) => ({
    address: account.user, smtpHost: '127.0.0.1', smtpPort, imapHost: '127.0.0.1', imapPort, ...extra,
  });

  it('salva a conta, guarda a senha sem devolver e testa o envio e a leitura', async () => {
    await admin('post', `/${CENTRO}`).send(settings()).expect(200);
    // Senha com os espaços que o Google mostra.
    await admin('post', `/${CENTRO}/password`).send({ password: 'abcd efgh ijkl mnop' }).expect(200);
    await admin('post', `/${CENTRO}`).send(settings({ sendCorrections: true, fetchInvoices: true })).expect(200);

    const ok = (await admin('post', `/${CENTRO}/test`).expect(200)).body as Json;
    expect(ok).toEqual({ ok: true, code: null, step: null });
    expect(smtp.logins.at(-1)).toBe(account.user);
    expect(imap.logins.at(-1)).toBe(account.user);

    const list = (await admin('get', '').expect(200)).body as Json[];
    const centro = list.find((row) => row.branch_id === CENTRO)!;
    expect(centro.account).toMatchObject({ address: account.user, send_corrections: true, fetch_invoices: true, last_test_ok: true, password_set_at: expect.any(String) });
    expect(centro.history[0]).toMatchObject({ kind: 'tested', detail: { ok: true } });
    // A senha não volta por nenhum caminho nem vai para o log.
    expect(JSON.stringify(list)).not.toContain('abcdefghijklmnop');
    expect(logLines.join('')).not.toContain('abcdefghijklmnop');
  });

  it('senha errada volta FA625 e servidor fora do ar volta FA626, com o resultado gravado', async () => {
    await admin('post', `/${CENTRO}`).send(settings()).expect(200);
    await admin('post', `/${CENTRO}/password`).send({ password: 'senha-errada' }).expect(200);
    expect((await admin('post', `/${CENTRO}/test`).expect(200)).body).toEqual({ ok: false, code: 'FA625', step: 'smtp' });

    // Envio certo, leitura com a porta trocada para uma fechada.
    await admin('post', `/${CENTRO}/password`).send({ password: account.pass }).expect(200);
    const closed = fakeImap(account);
    const closedPort = await listen(closed.server);
    await close(closed.server);
    await admin('post', `/${CENTRO}`).send(settings({ imapPort: closedPort })).expect(200);
    expect((await admin('post', `/${CENTRO}/test`).expect(200)).body).toEqual({ ok: false, code: 'FA626', step: 'imap' });
    const centro = ((await admin('get', '').expect(200)).body as Json[]).find((row) => row.branch_id === CENTRO)!;
    expect(centro.account).toMatchObject({ last_test_ok: false, last_test_code: 'FA626' });
    expect(logLines.join('')).not.toContain(account.pass);
    expect(logLines.join('')).not.toContain(account.user);
    await admin('post', `/${CENTRO}`).send(settings()).expect(200);
  });

  it('valida os dados e só quem tem mail.manage configura', async () => {
    expect(codeOf(await admin('post', `/${CENTRO}`).send(settings({ address: 'sem-arroba' })).expect(422))).toBe('FA622');
    expect(codeOf(await admin('post', `/${CENTRO}`).send(settings({ smtpPort: 70000 })).expect(422))).toBe('FA622');
    expect(codeOf(await admin('post', `/${CENTRO}`).send(settings({ smtpPort: '587' })).expect(422))).toBe('FA005');
    expect(codeOf(await admin('post', `/${CENTRO}`).send(settings({ fetchInvoices: 'sim' })).expect(422))).toBe('FA005');
    expect(codeOf(await admin('post', `/${CENTRO}/password`).send({ password: '   ' }).expect(422))).toBe('FA622');
    // Fora do teste, servidor da rede interna não entra.
    delete process.env.MAIL_TEST_PLAIN;
    try {
      expect(codeOf(await admin('post', `/${CENTRO}`).send(settings({ smtpHost: 'localhost' })).expect(422))).toBe('FA627');
      expect(codeOf(await admin('post', `/${CENTRO}`).send(settings({ imapHost: '10.0.0.5' })).expect(422))).toBe('FA627');
    } finally {
      process.env.MAIL_TEST_PLAIN = '1';
    }
    expect(codeOf(await admin('post', '/nao-e-uuid').send(settings()).expect(422))).toBe('FA005');
    for (const [method, path] of [['get', ''], ['post', `/${CENTRO}`], ['post', `/${CENTRO}/password`], ['post', `/${CENTRO}/test`]] as const) {
      const response = await admin(method, path, OPERATOR_EMAIL).send(method === 'post' ? settings({ password: 'x' }) : undefined);
      expect([response.status, codeOf(response)]).toEqual([403, 'FA002']);
    }
    await request(server()).get('/admin/mail/accounts').set('X-Forwarded-For', ip).expect(401);
  });
});
