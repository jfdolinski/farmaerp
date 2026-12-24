// Contador e envio dos XML contra o banco real: cadastro pela API, a rotina do mês, a exportação em
// partes e os e-mails saindo por um SMTP falso local (nenhum servidor de verdade é chamado).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { mkdtemp, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import yauzl from 'yauzl';
import { AccountantService } from './../src/accountant/accountant.service.js';
import { AppModule } from './../src/app.module.js';
import { XmlExportService } from './../src/xml-export/xml-export.service.js';
import { close, fakeSmtp, FakeSmtp, listen } from './fake-mail.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const ACCOUNT = { user: 'centro@farmaerp.test', pass: 'senhadeappteste1' };

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** Nomes dos arquivos dentro de um ZIP. */
function entries(content: Buffer): Promise<string[]> {
  return new Promise((resolve, reject) => {
    yauzl.fromBuffer(content, { lazyEntries: true }, (error, zip) => {
      if (error || !zip) return reject(error ?? new Error('zip'));
      const names: string[] = [];
      zip.on('error', reject);
      zip.on('end', () => resolve(names));
      zip.on('entry', (entry: yauzl.Entry) => {
        names.push(entry.fileName);
        zip.readEntry();
      });
      zip.readEntry();
    });
  });
}

/** O anexo (base64) de uma mensagem guardada pelo SMTP falso. */
function attachment(data: string): Buffer {
  const start = data.indexOf('Content-Type: application/zip');
  const body = data.slice(data.indexOf('\n\n', start) + 2);
  return Buffer.from(body.slice(0, body.indexOf('\n--')).replace(/\s+/g, ''), 'base64');
}

describe('contador e envio dos XML contra o banco real', () => {
  let app: INestApplication<App>;
  let pool: pg.Pool;
  let session: string;
  let exporter: XmlExportService;
  let service: AccountantService;
  let smtp: FakeSmtp;
  let port: number;
  let dir: string;
  let company: string;
  let root: string;
  const keys: string[] = [];
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${session}`);
  const data = (extra: Json = {}) => ({
    name: 'Escritório Contábil Teste', document: '11.222.333/0001-81', crc: 'PR-012345/O', phone: '(41) 3333-4444',
    emails: ['fiscal@contabil.test', 'socio@contabil.test'], autoSend: false, sendDay: 5,
    kinds: ['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported'], senderBranchId: CENTRO, ...extra,
  });
  const mine = async () => ((await call('get', '/admin/fiscal/accountants').expect(200)).body as Json).companies.find((c: Json) => c.id === company) as Json;
  const mailSettings = { address: ACCOUNT.user, smtpHost: '127.0.0.1', imapHost: '127.0.0.1', imapPort: 993, sendCorrections: false };
  /** Monta o arquivo do envio (a fila de exportação é do banco inteiro) e roda a fila de e-mail. */
  async function deliver(id: string, beforeMail?: () => Promise<void>) {
    for (let i = 0; i < 20; i += 1) {
      await exporter.tick();
      const status = (await pool.query<{ status: string }>('SELECT e.status FROM xml_export e JOIN accountant_dispatch d ON d.xml_export_id = e.id WHERE d.id = $1', [id])).rows[0].status;
      if (status !== 'queued' && status !== 'running') break;
    }
    await beforeMail?.();
    for (let i = 0; i < 10; i += 1) {
      const dispatch = (await mine()).dispatches.find((d: Json) => d.id === id) as Json;
      if (dispatch.status !== 'preparing' || dispatch.attempts > 0) return dispatch;
      await service.tick();
    }
    throw new Error('o envio não saiu da fila');
  }

  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), 'accountant-'));
    process.env.XML_EXPORT_DIR = dir;
    process.env.MAIL_TEST_PLAIN = '1';
    smtp = fakeSmtp(ACCOUNT);
    port = await listen(smtp.server);
    pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME, max: 1,
    });
    const branch = (await pool.query<Json>(
      `SELECT b.company_id, c.cnpj_root::text AS root, c.economic_group_id, (SELECT u.id FROM user_account u WHERE u.email = $2) AS user_id
         FROM branch b JOIN company c ON c.id = b.company_id WHERE b.id = $1`, [CENTRO, ADMIN])).rows[0];
    company = branch.company_id as string;
    root = branch.root as string;
    // Filas limpas e seis vendas importadas de maio de 2018.
    await pool.query("UPDATE accountant_dispatch SET status = 'failed', finished_at = now() WHERE status IN ('preparing', 'sending')");
    await pool.query("UPDATE xml_export SET status = 'failed', finished_at = now() WHERE status IN ('queued', 'running')");
    const importId = (await pool.query<{ id: string }>(
      "INSERT INTO document_import (economic_group_id, file_name, size_bytes, created_by) VALUES ($1, 'NOTAS.ZIP', 1000, $2) RETURNING id",
      [branch.economic_group_id, branch.user_id])).rows[0].id;
    for (let index = 0; index < 6; index += 1) {
      const key = `3518051234567800019965001${String(randomInt(1, 999_999_999)).padStart(9, '0')}1${randomInt(10_000_000, 99_999_999)}${index}`;
      keys.push(key);
      // Conteúdo que não comprime: cada nota ocupa perto de 3 KB no ZIP.
      const noise = Array.from({ length: 300 }, () => randomInt(1e9).toString(36)).join(' ');
      await pool.query(
        `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml)
         VALUES ($1, $2, $3, $4, '65', 1, $5, '2018-05-10T12:00:00-03:00', 50, 0, 50, 0, $6)`,
        [branch.economic_group_id, CENTRO, importId, key, 900 + index, `<nfeProc><chNFe>${key}</chNFe><det>${noise}</det></nfeProc>`]);
    }

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    session = ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
      .send({ email: ADMIN, password: PASSWORD }).expect(200)).body as Json).token as string;
    exporter = app.get(XmlExportService);
    service = app.get(AccountantService);
    await call('post', `/admin/mail/accounts/${CENTRO}`).send({ ...mailSettings, smtpPort: port }).expect(200);
    await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: ACCOUNT.pass }).expect(200);
  });

  afterAll(async () => {
    await pool.query("UPDATE accountant_dispatch SET status = 'failed', finished_at = now() WHERE status IN ('preparing', 'sending')");
    await pool.query("UPDATE xml_export SET status = 'failed', finished_at = now() WHERE status IN ('queued', 'running')");
    await pool.query('UPDATE accountant SET auto_send = false WHERE company_id = $1', [company]);
    await pool.query('UPDATE imported_sale SET deleted_at = now() WHERE access_key = ANY ($1)', [keys]);
    await pool.end();
    await app.close();
    await close(smtp.server);
    delete process.env.XML_EXPORT_DIR;
    delete process.env.MAIL_TEST_PLAIN;
    await rm(dir, { recursive: true, force: true });
  });

  it('cadastro: sem sessão 401, dados inválidos 422, e o que foi gravado volta na lista', async () => {
    await request(app.getHttpServer()).get('/admin/fiscal/accountants').set('X-Forwarded-For', ip()).expect(401);
    await request(app.getHttpServer()).put(`/admin/fiscal/accountants/${company}`).set('X-Forwarded-For', ip()).send(data()).expect(401);
    expect(((await call('put', `/admin/fiscal/accountants/${company}`).send(data({ emails: ['sem-arroba'] })).expect(422)).body as Json).code).toBe('FA425');
    expect(((await call('put', `/admin/fiscal/accountants/${company}`).send(data({ sendDay: 31 })).expect(422)).body as Json).code).toBe('FA005');
    expect(((await call('put', `/admin/fiscal/accountants/${company}`).send(data({ autoSend: 'sim' })).expect(422)).body as Json).code).toBe('FA005');
    expect(((await call('put', '/admin/fiscal/accountants/x').send(data()).expect(422)).body as Json).code).toBe('FA005');
    expect(((await call('post', `/admin/fiscal/accountants/${company}/dispatches`).send({ month: '2018-13' }).expect(422)).body as Json).code).toBe('FA005');

    await call('put', `/admin/fiscal/accountants/${company}`).send(data()).expect(200);
    const item = await mine();
    expect(item.accountant).toMatchObject({
      name: 'ESCRITÓRIO CONTÁBIL TESTE', document: '11222333000181', crc: 'PR-012345/O', phone: '4133334444',
      emails: ['fiscal@contabil.test', 'socio@contabil.test'], auto_send: false, send_day: 5, sender_branch_id: CENTRO,
    });
    expect(item.senders.map((s: Json) => s.id)).toContain(CENTRO);
  });

  it('enviar agora: um e-mail por parte, com o ZIP em anexo, para todos os e-mails do contador', async () => {
    // Partes pequenas para o arquivo de teste se dividir.
    exporter.partBytesLimit = 7000;
    try {
      const { id } = (await call('post', `/admin/fiscal/accountants/${company}/dispatches`).send({ month: '2018-05' }).expect(201)).body as Json;
      expect(((await call('post', `/admin/fiscal/accountants/${company}/dispatches`).send({ month: '2018-05' }).expect(409)).body as Json).code).toBe('FA427');
      const before = smtp.messages.length;
      const dispatch = await deliver(id as string);
      expect(dispatch).toMatchObject({ status: 'sent', period: '2018-05-01', trigger: 'manual', documents: 6, last_error: null, to: ['fiscal@contabil.test', 'socio@contabil.test'] });
      expect(dispatch.parts).toBeGreaterThan(1);
      expect(dispatch.parts_sent).toBe(dispatch.parts);

      const sent = smtp.messages.slice(before);
      expect(sent).toHaveLength(dispatch.parts);
      const found = new Set<string>();
      for (const [index, message] of sent.entries()) {
        expect(message.from).toContain(ACCOUNT.user);
        expect(message.to).toEqual(['RCPT TO:<fiscal@contabil.test>', 'RCPT TO:<socio@contabil.test>']);
        expect(message.data).toContain(`xml-${root}-2018-05-parte-${index + 1}-de-${dispatch.parts}.zip`);
        // O texto vai em quoted-printable: tira as quebras de linha suaves antes de conferir.
        expect(message.data.replace(/=\n/g, '')).toContain('referentes a 05/2018');
        expect(message.data.replace(/=\n/g, '')).toContain(`parte ${index + 1} de ${dispatch.parts}`);
        const names = await entries(attachment(message.data));
        expect(names).toContain('resumo.csv');
        for (const name of names.filter((n) => n.endsWith('.xml'))) found.add(name);
      }
      // As seis notas, cada uma numa parte só, na pasta da filial.
      expect([...found].map((name) => name.split('/').pop()?.slice(0, 44)).sort()).toEqual([...keys].sort());
      expect([...found].every((name) => /^\d{14}\/Importadas\/NFC-e\//.test(name))).toBe(true);
    } finally {
      exporter.partBytesLimit = Number.MAX_SAFE_INTEGER;
    }
  });

  it('arquivo que sumiu do servidor e senha recusada: o envio fica com o motivo, sem endereço', async () => {
    const { id } = (await call('post', `/admin/fiscal/accountants/${company}/dispatches`).send({ month: '2018-05' }).expect(201)).body as Json;
    const before = smtp.messages.length;
    const gone = await deliver(id as string, async () => {
      for (const file of await readdir(dir)) await rm(join(dir, file));
    });
    expect(gone).toMatchObject({ status: 'preparing', attempts: 1, parts_sent: 0, last_error: 'O arquivo dos XML não está mais no servidor; envie de novo' });
    expect(smtp.messages).toHaveLength(before);
    await pool.query("UPDATE accountant_dispatch SET status = 'failed', finished_at = now() WHERE id = $1", [id]);

    // A senha da conta da filial foi trocada no provedor: o servidor recusa.
    await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: 'outrasenhadeapp1' }).expect(200);
    try {
      const other = ((await call('post', `/admin/fiscal/accountants/${company}/dispatches`).send({ month: '2018-05' }).expect(201)).body as Json).id as string;
      const refused = await deliver(other);
      expect(refused).toMatchObject({ status: 'preparing', attempts: 1, last_error: 'O servidor de e-mail da filial recusou o usuário ou a senha' });
      expect(smtp.messages).toHaveLength(before);
      expect((await pool.query<{ failed: boolean }>('SELECT auth_failed_at IS NOT NULL AS failed FROM branch_mail_account WHERE branch_id = $1 AND deleted_at IS NULL', [CENTRO])).rows[0].failed).toBe(true);
      await pool.query("UPDATE accountant_dispatch SET status = 'failed', finished_at = now() WHERE id = $1", [other]);
    } finally {
      await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: ACCOUNT.pass }).expect(200);
    }
  });

  it('rotina do mês: cria o envio do mês anterior a partir do dia configurado, uma vez só', async () => {
    await call('put', `/admin/fiscal/accountants/${company}`).send(data({ autoSend: true, sendDay: 5 })).expect(200);
    // Um mês distante e sorteado: o banco de teste é reaproveitado entre as rodadas.
    const year = 2100 + randomInt(800);
    const scheduled = async () => (await mine()).dispatches.filter((d: Json) => d.trigger === 'schedule' && d.period === `${year}-02-01`) as Json[];
    await service.runDue(new Date(`${year}-03-04T08:00:00Z`));
    expect(await scheduled()).toHaveLength(0);
    const counts = await service.runDue(new Date(`${year}-03-05T08:00:00Z`));
    expect(counts.changed).toBeGreaterThanOrEqual(1);
    await service.runDue(new Date(`${year}-03-06T08:00:00Z`));
    const [dispatch] = await scheduled();
    expect(await scheduled()).toHaveLength(1);
    expect(dispatch).toMatchObject({ status: 'preparing', user_name: null, export_status: 'queued' });
    // Mês sem documento: a exportação termina vazia e nenhum e-mail sai.
    const before = smtp.messages.length;
    for (let i = 0; i < 20 && (await scheduled())[0].export_status !== 'done'; i += 1) await exporter.tick();
    await service.tick();
    expect((await scheduled())[0]).toMatchObject({ status: 'empty', documents: 0, parts: 0 });
    expect(smtp.messages).toHaveLength(before);
  });
});
