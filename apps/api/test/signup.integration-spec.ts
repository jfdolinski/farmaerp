// Cadastro da tela de entrada contra o banco real, com o servidor de e-mail falso local: pedido sem
// sessão, e-mail com o link pela conta da filial do CNPJ, confirmação e lista da plataforma.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { SignupMailService } from './../src/mail/signup-mail.service.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { close, fakeSmtp, listen } from './fake-mail.js';

const ADMIN_EMAIL = 'admin@farmaerp.test';
const OPERATOR_EMAIL = 'operador@farmaerp.test';
const DEV_PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const CENTRO_CNPJ = '11222333000181';
const WEB = 'http://retaguarda.local:3000';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

// CNPJ de teste, gerado ao acaso (válido no dígito, de ninguém).
function cnpj(): string {
  const base = Array.from({ length: 12 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits: number[]) => {
    const weights = digits.length === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    const rest = digits.reduce((sum, d, i) => sum + d * weights[i], 0) % 11;
    return rest < 2 ? 0 : 11 - rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}

describe('Cadastro da tela de entrada contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const logLines: string[] = [];
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const anonymous = (path: string, ip = newIp()) => request(server()).post(path).set('X-Forwarded-For', ip);
  const logged = (method: 'get' | 'post', path: string, email = ADMIN_EMAIL) =>
    request(server())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const account = { user: 'loja.cadastro@farmaerp.test', pass: 'abcdefghijklmnop' };
  const smtp = fakeSmtp(account);
  let smtpPort = 0;
  const savedWeb = process.env.WEB_URL;
  const person = (extra: Json = {}) => ({
    cnpj: CENTRO_CNPJ, email: `pessoa${randomInt(1e9)}@exemplo.test`, name: 'Maria de Souza', whatsapp: '(41) 99999-0000', ...extra,
  });
  const settings = () => ({ address: account.user, smtpHost: '127.0.0.1', smtpPort, imapHost: '127.0.0.1', imapPort: 993 });
  const listed = async (email: string) => ((await logged('get', '/platform/signups').expect(200)).body as Json[]).find((row) => row.email === email);
  const mailTo = (email: string) => smtp.messages.filter((message) => message.to.includes(`RCPT TO:<${email}>`));

  beforeAll(async () => {
    process.env.MAIL_TEST_PLAIN = '1';
    process.env.WEB_URL = WEB;
    smtpPort = await listen(smtp.server);
    const logger = new AppLogger(createPinoLogger(new Writable({ write: (chunk, _e, cb) => { logLines.push(String(chunk)); cb(); } })));
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).overrideProvider(AppLogger).useValue(logger).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN_EMAIL, OPERATOR_EMAIL]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', newIp())
        .send({ email, password: DEV_PASSWORD }).expect(200)).body as Json).token as string);
    }
    await logged('post', `/admin/mail/accounts/${CENTRO}`).send(settings()).expect(200);
    await logged('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: account.pass }).expect(200);
  });

  afterAll(async () => {
    delete process.env.MAIL_TEST_PLAIN;
    if (savedWeb === undefined) delete process.env.WEB_URL;
    else process.env.WEB_URL = savedWeb;
    await app.close();
    await close(smtp.server);
  });

  it('CNPJ de cliente: sai o e-mail com o link pela conta da filial; o link confirma o cadastro', async () => {
    const data = person();
    expect((await anonymous('/public/signup').send(data).expect(202)).body).toEqual({ ok: true });
    expect(await listed(data.email)).toMatchObject({ status: 'pending', cnpj: CENTRO_CNPJ, name: 'Maria de Souza', whatsapp: '41999990000', branch_name: 'Loja Centro' });

    const result = await app.get(SignupMailService).tick();
    expect(result).toMatchObject({ failed: 0 });
    expect(result.sent).toBeGreaterThanOrEqual(1);
    const [mail] = mailTo(data.email);
    expect(mail.from).toBe(`MAIL FROM:<${account.user}>`);
    expect(mail.data).toMatch(/^Subject: .*Finalize/m);
    // O texto pode vir quebrado em linhas (quoted-printable): junta antes de procurar o link.
    const plain = mail.data.replace(/=\n/g, '').replace(/=3D/g, '=');
    const token = /\/cadastro\/confirmar\?t=([0-9a-f]{64})/.exec(plain)?.[1];
    expect(token, 'link no e-mail').toBeDefined();
    expect(plain).toContain(`${WEB}/cadastro/confirmar?t=${token}`);
    expect(await listed(data.email)).toMatchObject({ status: 'sent', sent_at: expect.any(String), confirmed_at: null });

    expect((await anonymous('/public/signup/confirm').send({ token }).expect(200)).body).toEqual({ ok: true, name: 'Maria' });
    expect(await listed(data.email)).toMatchObject({ status: 'confirmed', confirmed_at: expect.any(String) });
    // Abrir o link de novo dá o mesmo resultado.
    expect((await anonymous('/public/signup/confirm').send({ token }).expect(200)).body).toEqual({ ok: true, name: 'Maria' });

    // O administrador da plataforma recebeu o aviso, pela conta da loja e sem os dados da pessoa.
    const notice = mailTo(ADMIN_EMAIL).at(-1)!;
    expect(notice.from).toBe(`MAIL FROM:<${account.user}>`);
    const noticeText = notice.data.replace(/=\n/g, '').replace(/=3D/g, '=');
    expect(noticeText).toMatch(/^Subject: .+/m);
    expect(noticeText).toContain('pela tela de entrada do Suri');
    expect(noticeText).toContain('11.222.333/0001-81');
    expect(noticeText).toContain(`${WEB}/plataforma?aba=cadastros`);
    expect(noticeText).not.toContain(data.email);
    expect(noticeText).not.toContain('Maria');
    expect(noticeText).not.toContain('99999');

    // O endereço de quem se cadastrou e o link não aparecem no log.
    const log = logLines.join('');
    expect(log).not.toContain(data.email);
    expect(log).not.toContain(token);
  });

  it('CNPJ que não é cliente: a resposta é a mesma, nenhum e-mail sai e o cadastro fica registrado', async () => {
    const data = person({ cnpj: cnpj() });
    const before = smtp.messages.length;
    expect((await anonymous('/public/signup').send(data).expect(202)).body).toEqual({ ok: true });
    await app.get(SignupMailService).tick();
    expect(mailTo(data.email)).toHaveLength(0);
    expect(smtp.messages.length).toBe(before);
    expect(await listed(data.email)).toMatchObject({ status: 'unknown_cnpj', client_name: null, branch_name: null });
  });

  it('dados inválidos: cada campo com o seu código', async () => {
    expect(codeOf(await anonymous('/public/signup').send(person({ cnpj: '11111111111111' })).expect(422))).toBe('FA211');
    expect(codeOf(await anonymous('/public/signup').send(person({ email: 'sem-arroba' })).expect(422))).toBe('FA240');
    expect(codeOf(await anonymous('/public/signup').send(person({ name: 'Acesse http://golpe.test' })).expect(422))).toBe('FA241');
    expect(codeOf(await anonymous('/public/signup').send(person({ whatsapp: '9999' })).expect(422))).toBe('FA242');
    expect(codeOf(await anonymous('/public/signup').send({}).expect(422))).toBe('FA211');
    expect(codeOf(await anonymous('/public/signup').send(person({ name: 'x'.repeat(400) })).expect(422))).toBe('FA005');
    expect(codeOf(await anonymous('/public/signup').send(person({ email: 42 })).expect(422))).toBe('FA005');
  });

  it('link desconhecido ou malformado: FA243', async () => {
    expect(codeOf(await anonymous('/public/signup/confirm').send({ token: 'f'.repeat(64) }).expect(422))).toBe('FA243');
    expect(codeOf(await anonymous('/public/signup/confirm').send({ token: 'abc' }).expect(422))).toBe('FA243');
    expect(codeOf(await anonymous('/public/signup/confirm').send({}).expect(422))).toBe('FA243');
  });

  it('sem WEB_URL, nenhum e-mail sai e o cadastro espera na fila', async () => {
    const data = person();
    await anonymous('/public/signup').send(data).expect(202);
    delete process.env.WEB_URL;
    try {
      expect(await app.get(SignupMailService).tick()).toMatchObject({ sent: 0, failed: 0 });
      expect(mailTo(data.email)).toHaveLength(0);
      expect(await listed(data.email)).toMatchObject({ status: 'pending' });
    } finally {
      process.env.WEB_URL = WEB;
    }
    expect((await app.get(SignupMailService).tick()).sent).toBeGreaterThanOrEqual(1);
    expect(mailTo(data.email)).toHaveLength(1);
  });

  it('aviso na retaguarda: conta o que chegou depois que o administrador abriu a lista, e abrir a lista zera', async () => {
    await logged('get', '/platform/signups').expect(200);
    expect((await logged('get', '/platform/signups/unseen').expect(200)).body).toEqual({ count: 0 });
    const data = person({ cnpj: cnpj() });
    await anonymous('/public/signup').send(data).expect(202);
    expect((await logged('get', '/platform/signups/unseen').expect(200)).body).toEqual({ count: 1 });
    const list = (await logged('get', '/platform/signups').expect(200)).body as Json[];
    expect(list.filter((row) => row.is_new).map((row) => row.email)).toEqual([data.email]);
    expect((await logged('get', '/platform/signups/unseen').expect(200)).body).toEqual({ count: 0 });
    expect(((await logged('get', '/platform/signups').expect(200)).body as Json[]).some((row) => row.is_new)).toBe(false);
    expect(codeOf(await logged('get', '/platform/signups/unseen', OPERATOR_EMAIL).expect(403))).toBe('FA002');
    await request(server()).get('/platform/signups/unseen').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('CNPJ que não é cliente não gera aviso por e-mail', async () => {
    const before = mailTo(ADMIN_EMAIL).length;
    await anonymous('/public/signup').send(person({ cnpj: cnpj() })).expect(202);
    expect(await app.get(SignupMailService).tick()).toMatchObject({ notices: 0 });
    expect(mailTo(ADMIN_EMAIL)).toHaveLength(before);
  });

  it('a lista é só do administrador da plataforma, e exige sessão', async () => {
    expect(codeOf(await logged('get', '/platform/signups', OPERATOR_EMAIL).expect(403))).toBe('FA002');
    await request(server()).get('/platform/signups').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('o mesmo endereço de rede não passa de 8 cadastros por minuto', async () => {
    const ip = newIp();
    for (let i = 0; i < 8; i += 1) await anonymous('/public/signup', ip).send(person({ cnpj: cnpj() })).expect(202);
    await anonymous('/public/signup', ip).send(person({ cnpj: cnpj() })).expect(429);
  });
});
