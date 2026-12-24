// Exportação de XML contra o banco real: o pedido pela API, a rotina que monta o ZIP e o download.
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
import { AppModule } from './../src/app.module.js';
import { XmlExportService } from './../src/xml-export/xml-export.service.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

function unzip(content: Buffer): Promise<Map<string, string>> {
  return new Promise((resolve, reject) => {
    yauzl.fromBuffer(content, { lazyEntries: true }, (error, zip) => {
      if (error || !zip) return reject(error ?? new Error('zip'));
      const files = new Map<string, string>();
      zip.on('error', reject);
      zip.on('end', () => resolve(files));
      zip.on('entry', (entry: yauzl.Entry) => {
        zip.openReadStream(entry, (streamError, stream) => {
          if (streamError || !stream) return reject(streamError ?? new Error('entrada'));
          const chunks: Buffer[] = [];
          stream.on('data', (chunk: Buffer) => chunks.push(chunk));
          stream.on('end', () => {
            files.set(entry.fileName, Buffer.concat(chunks).toString('utf8'));
            zip.readEntry();
          });
        });
      });
      zip.readEntry();
    });
  });
}

describe('exportação de XML contra o banco real', () => {
  let app: INestApplication<App>;
  let pool: pg.Pool;
  let session: string;
  let service: XmlExportService;
  let dir: string;
  let company: string;
  let cnpj: string;
  const keys: string[] = [];
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${session}`);
  const binary = (path: string) => call('get', path).buffer(true).parse((res, done) => {
    const chunks: Buffer[] = [];
    res.on('data', (chunk: Buffer) => chunks.push(chunk));
    res.on('end', () => done(null, Buffer.concat(chunks)));
  });
  const body = (extra: Json = {}) => ({ companyId: company, branchId: CENTRO, from: '2019-03-01', to: '2019-03-31', kinds: ['imported', 'events'], ...extra });
  /** Roda a rotina até esta exportação sair da fila (a fila é do banco inteiro). */
  async function run(id: string) {
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      const item = ((await call('get', '/admin/fiscal/xml-exports').expect(200)).body as Json).exports.find((e: Json) => e.id === id) as Json;
      if (item.status !== 'queued' && item.status !== 'running') return item;
    }
    throw new Error('a exportação não saiu da fila');
  }

  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), 'xml-export-'));
    process.env.XML_EXPORT_DIR = dir;
    pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME, max: 1,
    });
    const branch = (await pool.query<Json>(
      'SELECT b.company_id, b.cnpj, c.economic_group_id, (SELECT u.id FROM user_account u WHERE u.email = $2) AS user_id FROM branch b JOIN company c ON c.id = b.company_id WHERE b.id = $1',
      [CENTRO, ADMIN])).rows[0];
    company = branch.company_id as string;
    cnpj = (branch.cnpj as string).trim();
    // Fila limpa e três vendas importadas de março de 2019 (duas NFC-e, uma delas cancelada, e uma NF-e).
    await pool.query("UPDATE xml_export SET status = 'failed', finished_at = now() WHERE status IN ('queued', 'running')");
    const importId = (await pool.query<{ id: string }>(
      "INSERT INTO document_import (economic_group_id, file_name, size_bytes, created_by) VALUES ($1, 'NOTAS.ZIP', 1000, $2) RETURNING id",
      [branch.economic_group_id, branch.user_id])).rows[0].id;
    for (const [index, [model, canceled]] of ([['65', false], ['65', true], ['55', false]] as const).entries()) {
      const key = `3519031234567800019955001${String(randomInt(1, 999_999_999)).padStart(9, '0')}1${randomInt(10_000_000, 99_999_999)}${index}`;
      keys.push(key);
      await pool.query(
        `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml, canceled_at)
         VALUES ($1, $2, $3, $4, $5, 1, $6, '2019-03-10T12:00:00-03:00', 1234.5, 0, 1234.5, 0, $7, CASE WHEN $8 THEN now() END)`,
        [branch.economic_group_id, CENTRO, importId, key, model, 700 + index, `<nfeProc><chNFe>${key}</chNFe>${'<det>ITEM DE TESTE, AÇÚCAR</det>'.repeat(40)}</nfeProc>`, canceled]);
    }

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    session = ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
      .send({ email: ADMIN, password: PASSWORD }).expect(200)).body as Json).token as string;
    service = app.get(XmlExportService);
  });

  afterAll(async () => {
    await pool.query("UPDATE xml_export SET status = 'failed', finished_at = now() WHERE status IN ('queued', 'running')");
    await pool.query('UPDATE imported_sale SET deleted_at = now() WHERE access_key = ANY ($1)', [keys]);
    await pool.end();
    await app.close();
    delete process.env.XML_EXPORT_DIR;
    await rm(dir, { recursive: true, force: true });
  });

  it('sem sessão, responde 401; pedido inválido, 422', async () => {
    await request(app.getHttpServer()).get('/admin/fiscal/xml-exports').set('X-Forwarded-For', ip()).expect(401);
    await request(app.getHttpServer()).post('/admin/fiscal/xml-exports').set('X-Forwarded-For', ip()).send(body()).expect(401);
    expect(((await call('post', '/admin/fiscal/xml-exports').send(body({ from: 'março' })).expect(422)).body as Json).code).toBe('FA005');
    expect(((await call('post', '/admin/fiscal/xml-exports').send(body({ kinds: ['tudo'] })).expect(422)).body as Json).code).toBe('FA005');
    expect(((await call('post', '/admin/fiscal/xml-exports').send(body({ companyId: 'x' })).expect(422)).body as Json).code).toBe('FA005');
    const list = (await call('get', '/admin/fiscal/xml-exports').expect(200)).body as Json;
    expect(list.companies.find((c: Json) => c.id === company).branches.map((b: Json) => b.id)).toContain(CENTRO);
  });

  it('pede, a rotina monta um ZIP com as pastas e o resumo, e o download entrega o arquivo', async () => {
    const { id } = (await call('post', '/admin/fiscal/xml-exports').send(body()).expect(201)).body as Json;
    // Uma por pessoa de cada vez.
    expect(((await call('post', '/admin/fiscal/xml-exports').send(body()).expect(409)).body as Json).code).toBe('FA420');
    expect(((await call('get', `/admin/fiscal/xml-exports/${id}/parts/1`).expect(410)).body as Json).code).toBe('FA421');

    const item = await run(id as string);
    expect(item).toMatchObject({ status: 'done', documents: 3, parts: 1, origin: 'manual', date_from: '2019-03-01', date_to: '2019-03-31' });
    expect(item.bytes).toBeGreaterThan(100);

    const response = await binary(`/admin/fiscal/xml-exports/${id}/parts/1`).expect(200);
    expect(response.headers['content-type']).toBe('application/zip');
    expect(response.headers['content-disposition']).toMatch(/^attachment; filename="xml-\d{8}-2019-03-01-a-2019-03-31\.zip"$/);
    expect((response.body as Buffer).length).toBe(item.bytes);
    const files = await unzip(response.body as Buffer);
    expect([...files.keys()].sort()).toEqual([
      `${cnpj}/Importadas/NF-e/${keys[2]}-nfe.xml`,
      `${cnpj}/Importadas/NFC-e/${keys[0]}-nfce.xml`,
      `${cnpj}/Importadas/NFC-e/${keys[1]}-nfce.xml`,
      'resumo.csv',
    ].sort());
    expect(files.get(`${cnpj}/Importadas/NFC-e/${keys[0]}-nfce.xml`)).toContain(`<chNFe>${keys[0]}</chNFe>`);
    expect(files.get(`${cnpj}/Importadas/NFC-e/${keys[0]}-nfce.xml`)).toContain('AÇÚCAR');
    const summary = files.get('resumo.csv')!.replace(/^\uFEFF/, '').trim().split('\r\n');
    expect(summary[0]).toBe('CNPJ da filial;Pasta;Arquivo;Modelo;Série;Número;Chave de acesso;Data;Valor;Situação');
    expect(summary.slice(1)).toEqual([
      `${cnpj};Importadas/NFC-e;${keys[0]}-nfce.xml;65;1;700; ${keys[0]};10/03/2019;1234,50;AUTORIZADA`,
      `${cnpj};Importadas/NFC-e;${keys[1]}-nfce.xml;65;1;701; ${keys[1]};10/03/2019;1234,50;CANCELADA`,
      `${cnpj};Importadas/NF-e;${keys[2]}-nfe.xml;55;1;702; ${keys[2]};10/03/2019;1234,50;AUTORIZADA`,
    ]);
    expect(((await call('get', `/admin/fiscal/xml-exports/${id}/parts/2`).expect(410)).body as Json).code).toBe('FA421');

    // O arquivo sumiu do disco: o download avisa para pedir de novo.
    await rm(join(dir, `${id}-1.zip`));
    expect(((await call('get', `/admin/fiscal/xml-exports/${id}/parts/1`).expect(410)).body as Json).code).toBe('FA421');
  });

  it('arquivo acima do limite sai em partes, cada uma com o seu resumo', async () => {
    service.partBytesLimit = 1500;
    try {
      const { id } = (await call('post', '/admin/fiscal/xml-exports').send(body({ kinds: ['imported'] })).expect(201)).body as Json;
      const item = await run(id as string);
      expect(item).toMatchObject({ status: 'done', documents: 3, parts: 3 });
      const all = new Set<string>();
      for (let part = 1; part <= 3; part += 1) {
        const response = await binary(`/admin/fiscal/xml-exports/${id}/parts/${part}`).expect(200);
        expect(response.headers['content-disposition']).toContain(`-parte-${part}-de-3.zip`);
        const files = await unzip(response.body as Buffer);
        expect(files.size).toBe(2);
        expect(files.get('resumo.csv')!.trim().split('\r\n')).toHaveLength(2);
        for (const name of files.keys()) if (name !== 'resumo.csv') all.add(name);
      }
      expect(all.size).toBe(3);
      expect((await readdir(dir)).filter((name) => name.startsWith(`${id}-`)).sort()).toEqual([`${id}-1.zip`, `${id}-2.zip`, `${id}-3.zip`]);
    } finally {
      service.partBytesLimit = Number.MAX_SAFE_INTEGER;
    }
  });

  it('período sem documento termina sem arquivo', async () => {
    const { id } = (await call('post', '/admin/fiscal/xml-exports').send(body({ from: '2018-01-01', to: '2018-01-31' })).expect(201)).body as Json;
    expect(await run(id as string)).toMatchObject({ status: 'done', documents: 0, parts: 0, bytes: 0 });
    expect(((await call('get', `/admin/fiscal/xml-exports/${id}/parts/1`).expect(410)).body as Json).code).toBe('FA421');
  });
});
