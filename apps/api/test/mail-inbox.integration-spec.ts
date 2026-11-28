// Leitura da caixa de e-mail da filial contra o banco real, com uma caixa falsa em memória no lugar
// do IMAP. Nenhum teste fala com servidor de e-mail de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { gzipSync } from 'node:zlib';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { MailInboxService } from './../src/mail/mail-inbox.service.js';
import type { Mailbox, MailMessage } from './../src/mail/mailbox.js';
import { buildNfe, testCnpj } from './nfe-fixture.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const CENTRO_CNPJ = '11222333000181';
const SUL_CNPJ = '11222333000262';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

interface FakeAttachment {
  part: string;
  name: string;
  kind: 'xml' | 'archive';
  content: Buffer;
  size?: number;
}

/** Caixa de entrada em memória, com o que a rotina pediu. */
class FakeMailbox {
  uidValidity = '1001';
  messages = new Map<number, { receivedAt: Date; attachments: FakeAttachment[] }>();
  seen = new Set<number>();
  downloads: string[] = [];
  failOpen: unknown = null;
  opened = 0;
  closed = 0;
  private nextUid = 1;

  add(attachments: FakeAttachment[], receivedAt = new Date()): number {
    const uid = this.nextUid;
    this.nextUid += 1;
    this.messages.set(uid, { receivedAt, attachments });
    return uid;
  }

  connection(): Mailbox {
    return {
      open: async () => {
        this.opened += 1;
        if (this.failOpen) throw this.failOpen;
        return { uidValidity: this.uidValidity, uidNext: this.nextUid };
      },
      uidsAfter: async (lastUid, since) =>
        [...this.messages.entries()]
          .filter(([uid, message]) => (lastUid === null ? message.receivedAt >= since : uid > lastUid))
          .map(([uid]) => uid)
          .sort((x, y) => x - y),
      messages: async (uids) =>
        uids.map((uid): MailMessage => {
          const message = this.messages.get(uid)!;
          return {
            uid,
            receivedAt: message.receivedAt,
            attachments: message.attachments.map((a) => ({ part: a.part, name: a.name, kind: a.kind, size: a.size ?? a.content.length })),
          };
        }),
      download: async (uid, part, maxBytes) => {
        this.downloads.push(`${uid}/${part}`);
        const content = this.messages.get(uid)?.attachments.find((a) => a.part === part)?.content ?? null;
        return content && content.length <= maxBytes ? content : null;
      },
      markSeen: async (uid) => {
        this.seen.add(uid);
      },
      close: async () => {
        this.closed += 1;
      },
    };
  }
}

/** Um .zip simples (sem compressão) com os arquivos dados. */
function zipOf(files: { name: string; content: Buffer }[]): Buffer {
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc32 = (data: Buffer) => {
    let c = 0xffffffff;
    for (const byte of data) c = crcTable[(c ^ byte) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  };
  const locals: Buffer[] = [];
  const centrals: Buffer[] = [];
  let offset = 0;
  for (const file of files) {
    const name = Buffer.from(file.name);
    const crc = crc32(file.content);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(file.content.length, 18);
    local.writeUInt32LE(file.content.length, 22);
    local.writeUInt16LE(name.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(file.content.length, 20);
    central.writeUInt32LE(file.content.length, 24);
    central.writeUInt16LE(name.length, 28);
    central.writeUInt32LE(offset, 42);
    locals.push(local, name, file.content);
    centrals.push(central, name);
    offset += local.length + name.length + file.content.length;
  }
  const centralSize = centrals.reduce((total, part) => total + part.length, 0);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(files.length, 8);
  end.writeUInt16LE(files.length, 10);
  end.writeUInt32LE(centralSize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, ...centrals, end]);
}

describe('leitura da caixa de e-mail da filial', () => {
  let app: INestApplication<App>;
  let token: string;
  const box = new FakeMailbox();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${token}`);
  const settings = (fetchInvoices: boolean) => ({
    address: 'centro@farmacia.test', smtpHost: 'smtp.farmacia.test', smtpPort: 587, imapHost: 'imap.farmacia.test', imapPort: 993,
    fetchInvoices,
  });
  const branchMail = async () =>
    ((await call('get', '/admin/mail/accounts').expect(200)).body as Json[]).find((row) => row.branch_id === CENTRO) as Json;
  const invoices = async () => (await call('get', '/admin/purchase-invoices').expect(200)).body as Json[];
  /** Desliga e liga a leitura: a conta fica na hora de ler de novo. */
  const due = async () => {
    await call('post', `/admin/mail/accounts/${CENTRO}`).send(settings(false)).expect(200);
    await call('post', `/admin/mail/accounts/${CENTRO}`).send(settings(true)).expect(200);
  };
  const xml = (note: { xml: string }) => Buffer.from(note.xml, 'utf8');

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp())
      .send({ email: ADMIN, password: PASSWORD }).expect(200);
    token = (response.body as Json).token as string;
    await call('post', `/admin/mail/accounts/${CENTRO}`).send(settings(false)).expect(200);
    await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: 'senhadeappteste1' }).expect(200);
    await call('post', `/admin/mail/accounts/${CENTRO}`).send(settings(true)).expect(200);
    const service = app.get(MailInboxService);
    service.openMailbox = async (_account, password) => {
      // A senha chega aberta só aqui, na hora de entrar na caixa.
      expect(password).toBe('senhadeappteste1');
      return box.connection();
    };
  });

  afterAll(async () => {
    await call('post', `/admin/mail/accounts/${CENTRO}`).send(settings(false));
    await app.close();
  });

  it('importa os XML da filial (soltos e compactados), marca como lida só a mensagem com nota e registra o resto', async () => {
    const loose = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M1-${randomInt(1e9)}` }] });
    const zipped = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M2-${randomInt(1e9)}` }] });
    const gzipped = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M3-${randomInt(1e9)}` }] });
    const otherBranch = buildNfe({ destCnpj: SUL_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M4-${randomInt(1e9)}` }] });
    const old = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M5-${randomInt(1e9)}` }] });

    // Mensagem de 40 dias atrás: fica fora da primeira leitura.
    const oldUid = box.add([{ part: '2', name: 'antiga.xml', kind: 'xml', content: xml(old) }], new Date(Date.now() - 40 * 86_400_000));
    const looseUid = box.add([{ part: '2', name: 'NFe.xml', kind: 'xml', content: xml(loose) }]);
    const zipUid = box.add([{
      part: '2', name: 'notas.zip', kind: 'archive',
      content: zipOf([{ name: 'pasta/nota.xml', content: xml(zipped) }, { name: 'outra.xml', content: xml(otherBranch) }, { name: 'leia.txt', content: Buffer.from('oi') }]),
    }]);
    const gzUid = box.add([{ part: '3', name: 'nota.xml.gz', kind: 'archive', content: gzipSync(xml(gzipped)) }]);
    const plainUid = box.add([]);
    const otherUid = box.add([{ part: '2', name: 'filial-sul.xml', kind: 'xml', content: xml(otherBranch) }]);
    const junkUid = box.add([{ part: '2', name: 'evento.xml', kind: 'xml', content: Buffer.from('<procEventoNFe>nada</procEventoNFe>') }]);
    const bigUid = box.add([{ part: '2', name: 'grande.zip', kind: 'archive', content: Buffer.alloc(10), size: 60 * 1024 * 1024 }]);
    const brokenUid = box.add([{ part: '2', name: 'quebrado.zip', kind: 'archive', content: Buffer.from('PK\u0003\u0004 não é zip') }]);

    await app.get(MailInboxService).tick();
    expect(box.closed).toBe(box.opened);

    const list = await invoices();
    for (const note of [loose, zipped, gzipped]) {
      expect(list.find((row) => row.access_key === note.key)).toMatchObject({ source: 'email', status: 'review' });
    }
    expect(list.some((row) => row.access_key === old.key || row.access_key === otherBranch.key)).toBe(false);
    // Só as mensagens de onde saiu nota ficam como lidas.
    expect([...box.seen].sort((x, y) => x - y)).toEqual([looseUid, zipUid, gzUid]);
    // O anexo grande demais nem é baixado; a mensagem antiga também não.
    expect(box.downloads).not.toContain(`${bigUid}/2`);
    expect(box.downloads).not.toContain(`${oldUid}/2`);

    const mail = await branchMail();
    expect(mail.account).toMatchObject({ inbox_last_code: null, auth_failed_at: null, inbox_last_run_at: expect.any(String) });
    const outcomes = (mail.messages as Json[]).map((m) => [m.outcome, m.xml_count, m.imported_count, m.reason_code]);
    // Do mais novo para o mais antigo; a mensagem sem anexo não aparece.
    expect(outcomes).toEqual([
      ['problem', 0, 0, 'FA651'],
      ['problem', 0, 0, 'FA650'],
      ['ignored', 1, 0, 'FA930'],
      ['ignored', 1, 0, 'FA649'],
      ['imported', 1, 1, null],
      ['imported', 2, 1, 'FA649'],
      ['imported', 1, 1, null],
    ]);
    expect(mail.messages.length).toBe(7);
    expect(plainUid).toBeGreaterThan(0);
    expect(otherUid).toBeGreaterThan(0);
    expect(junkUid).toBeGreaterThan(0);
    expect(brokenUid).toBeGreaterThan(0);
  });

  it('a leitura seguinte pega só o que chegou depois; nota repetida conta como já recebida', async () => {
    const again = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M6-${randomInt(1e9)}` }] });
    box.downloads = [];
    // Antes da hora (15 minutos), a conta não é lida.
    await app.get(MailInboxService).tick();
    const openedBefore = box.opened;
    const first = box.add([{ part: '2', name: 'a.xml', kind: 'xml', content: xml(again) }]);
    const repeat = box.add([{ part: '2', name: 'b.xml', kind: 'xml', content: xml(again) }]);
    await app.get(MailInboxService).tick();
    expect(box.opened).toBe(openedBefore);
    await due();
    await app.get(MailInboxService).tick();
    expect(box.downloads).toEqual([`${first}/2`, `${repeat}/2`]);
    expect([...box.seen]).toEqual(expect.arrayContaining([first, repeat]));
    const [latest, previous] = (await branchMail()).messages as Json[];
    expect(latest).toMatchObject({ outcome: 'duplicate', xml_count: 1, imported_count: 0 });
    expect(previous).toMatchObject({ outcome: 'imported', imported_count: 1 });
    const id = (await invoices()).find((row) => row.access_key === again.key)?.id as string;
    expect(latest.invoice_ids).toEqual([id]);
  });

  it('caixa nova (outro UIDVALIDITY) recomeça pelos últimos 30 dias, sem repetir nota', async () => {
    box.uidValidity = '2002';
    box.downloads = [];
    await due();
    await app.get(MailInboxService).tick();
    // Tudo o que está na janela é lido de novo; as notas já estavam no sistema.
    expect(box.downloads.length).toBeGreaterThan(0);
    const messages = (await branchMail()).messages as Json[];
    expect(messages[0]).toMatchObject({ outcome: 'duplicate' });
  });

  it('senha recusada para a conta e aparece na tela; senha nova volta a ler', async () => {
    box.failOpen = Object.assign(new Error('Authentication failed'), { authenticationFailed: true });
    await due();
    await app.get(MailInboxService).tick();
    expect((await branchMail()).account).toMatchObject({ inbox_last_code: 'FA625', auth_failed_at: expect.any(String) });
    // Parada: nem tenta de novo.
    const opened = box.opened;
    await app.get(MailInboxService).tick();
    expect(box.opened).toBe(opened);
    box.failOpen = null;
    await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: 'senhadeappteste1' }).expect(200);
    expect((await branchMail()).account).toMatchObject({ auth_failed_at: null, inbox_last_code: null });
    await app.get(MailInboxService).tick();
    expect(box.opened).toBe(opened + 1);
    expect((await branchMail()).account).toMatchObject({ inbox_last_code: null });
  });
});
