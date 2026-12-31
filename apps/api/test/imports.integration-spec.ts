// Importação das notas do sistema anterior pela API contra o banco real: envio em partes, fila,
// processamento do .zip e relatório. O .zip é montado aqui (entradas sem compressão).
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Writable } from 'node:stream';
import { crc32 } from 'node:zlib';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { DatabaseService } from './../src/database.service.js';
import { AppModule } from './../src/app.module.js';
import { ImportsService } from './../src/imports/imports.service.js';
import { cancelXml, KEY, NFE_KEY, nfceXml, nfeXml } from './import-fixtures.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

/** CNPJ com dígitos certos, de uma raiz sorteada (não é de ninguém de propósito). */
function randomCnpj(): string {
  const digits = [...Array.from({ length: 8 }, () => randomInt(10)), 0, 0, 0, 1];
  for (const weights of [[5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2], [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2]]) {
    const sum = weights.reduce((total, weight, index) => total + weight * digits[index], 0);
    const rest = sum % 11;
    digits.push(rest < 2 ? 0 : 11 - rest);
  }
  return digits.join('');
}

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** .zip mínimo (método "stored"): cabeçalhos locais, diretório central e o fim. */
function zip(files: [string, string][]): Buffer {
  const locals: Buffer[] = [];
  const centrals: Buffer[] = [];
  let offset = 0;
  for (const [name, text] of files) {
    const data = Buffer.from(text, 'utf8');
    const fileName = Buffer.from(name, 'utf8');
    const crc = crc32(data);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(data.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(fileName.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0x0800, 8);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(data.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(fileName.length, 28);
    central.writeUInt32LE(offset, 42);
    locals.push(local, fileName, data);
    centrals.push(central, fileName);
    offset += local.length + fileName.length + data.length;
  }
  const centralSize = centrals.reduce((sum, part) => sum + part.length, 0);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(files.length, 8);
  end.writeUInt16LE(files.length, 10);
  end.writeUInt32LE(centralSize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, ...centrals, end]);
}

describe('importação das notas contra o banco real', () => {
  let app: INestApplication<App>;
  let dir: string;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const previous = { ...process.env };
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  beforeAll(async () => {
    dir = mkdtempSync(join(tmpdir(), 'farmaerp-imports-'));
    process.env.IMPORTS_DIR = dir;
    process.env.IMPORTS_WORKER = 'off';
    const destination = new Writable({ write(_chunk: Buffer, _encoding, callback) { callback(); } });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
    rmSync(dir, { recursive: true, force: true });
    process.env = previous;
  });

  it('envia em partes, processa o .zip e o relatório mostra o que entrou e o que ficou de fora', async () => {
    // Chave e códigos novos a cada execução (o banco de desenvolvimento não é zerado).
    const key = `${KEY.slice(0, 25)}${String(randomInt(1e9)).padStart(9, '0')}${KEY.slice(34)}`;
    const cancelKey = `${KEY.slice(0, 25)}${String(randomInt(1e9)).padStart(9, '0')}${KEY.slice(34)}`;
    const codeA = `IMP${randomInt(1e9)}`;
    const purchaseKey = `${NFE_KEY.slice(0, 25)}${String(randomInt(1e9)).padStart(9, '0')}${NFE_KEY.slice(34)}`;
    const note = (k: string) => nfceXml().split(KEY).join(k).replace('<cProd>000123</cProd>', `<cProd>${codeA}</cProd>`)
      .replace('<cProd>B-9</cProd>', `<cProd>${codeA}B</cProd>`).replace('<cEAN>7891234567895</cEAN>', '<cEAN>7896004713656</cEAN>');
    const content = zip([
      ['2026/06/nota.xml', note(key)],
      ['2026/06/outra.xml', note(cancelKey)],
      ['2026/06/cancelada.xml', cancelXml().split(KEY).join(cancelKey)],
      ['2026/06/nfe55.xml', note(key).split(key).join(key.replace(/65(001)/, '55$1')).replace('<mod>65</mod>', '<mod>55</mod>')],
      // Compra do fornecedor para a filial do seed (vem antes no arquivo, mas é lida na segunda passada).
      ['compras/nfe-compra.xml', nfeXml({ key: purchaseKey })],
      ['leia-me.txt', 'arquivo que não é nota'],
    ]);

    expect(codeOf(await call('post', '/admin/imports', OPERATOR).send({ fileName: 'notas.zip', size: content.length }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/imports').send({ fileName: 'notas.exe', size: content.length }).expect(422))).toBe('FA740');
    const { id } = (await call('post', '/admin/imports').send({ fileName: 'notas.zip', size: content.length }).expect(201)).body as { id: string };
    const half = Math.floor(content.length / 2);
    const put = (part: number, body: Buffer) =>
      call('put', `/admin/imports/${id}/parts/${part}`).set('Content-Type', 'application/octet-stream').send(body);
    expect(codeOf(await put(2, content.subarray(half)).expect(409))).toBe('FA741');
    expect((await put(1, content.subarray(0, half)).expect(200)).body).toEqual({ received: half });
    expect(codeOf(await call('post', `/admin/imports/${id}/complete`).expect(409))).toBe('FA741');
    await put(2, content.subarray(half)).expect(200);
    await call('post', `/admin/imports/${id}/complete`).expect(200);

    // Processa a fila até chegar neste arquivo.
    const service = app.get(ImportsService);
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      const status = ((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).status as string;
      if (status === 'done' || status === 'failed') break;
    }
    const report = (await call('get', `/admin/imports/${id}`).expect(200)).body as Json;
    expect(report).toMatchObject({
      status: 'done',
      // A NF-e 55 emitida pela loja para CPF é venda; a compra entra no estoque.
      totals: { entries: 6, imported: 4, canceled: 1, ignored: 1, failed: 0, models: { '65': 2, '55': 2 } },
      problems: [],
      last_numbers: expect.arrayContaining([
        expect.objectContaining({ branch_name: 'LOJA CENTRO', model: '65', series: 1 }),
        expect.objectContaining({ branch_name: 'LOJA CENTRO', model: '55', series: 1 }),
      ]),
    });
    expect(((await call('get', '/admin/imports').expect(200)).body as Json[]).map((row) => row.id)).toContain(id);

    // A venda importada aparece na consulta, com o detalhe e o XML.
    const sales = (await call('get', '/admin/imported-sales?from=2026-06-10&to=2026-06-10').expect(200)).body as Json[];
    let found: Json | null = null;
    for (const row of sales) {
      const detail = (await call('get', `/admin/imported-sales/${row.id as string}`).expect(200)).body as Json;
      if (detail.access_key === key) {
        found = detail;
        break;
      }
    }
    expect(found).toMatchObject({ number: 42, model: '65', canceled_at: null, items: [{ legacy_code: codeA }, { legacy_code: `${codeA}B` }] });
    const xml = await call('get', `/admin/imported-sales/${found?.id as string}/xml`).expect(200);
    expect(xml.headers['content-type']).toContain('application/xml');
    expect(xml.headers['content-disposition']).toContain(`NFCe-${key}.xml`);
    expect(xml.text).toContain('<nfeProc');
    expect(codeOf(await call('get', '/admin/imported-sales?from=10-06-2026').expect(422))).toBe('FA005');

    // A compra em NF-e aparece nas notas importadas, com o item ligado ao código do fornecedor.
    const notes = (await call('get', '/admin/imported-notes?from=2026-05-02&to=2026-05-02&kind=purchase').expect(200)).body as Json[];
    let purchase: Json | null = null;
    for (const row of notes) {
      const detail = (await call('get', `/admin/imported-notes/${row.id as string}`).expect(200)).body as Json;
      if (detail.access_key === purchaseKey) {
        purchase = detail;
        break;
      }
    }
    expect(purchase).toMatchObject({ kind: 'purchase', supplier_name: 'DISTRIBUIDORA EXEMPLO SA', items: [{ supplier_code: 'FORN-77', note_quantity: 3 }] });
    const nfeFile = await call('get', `/admin/imported-notes/${purchase?.id as string}/xml`).expect(200);
    expect(nfeFile.headers['content-disposition']).toContain(`NFe-${purchaseKey}.xml`);
    expect(codeOf(await call('get', '/admin/imported-notes?kind=venda').expect(422))).toBe('FA005');

    // Reprocessar o fracionamento: a prévia abre, e o que já está certo não é aceito.
    expect((await call('get', '/admin/imported-notes/fractions').expect(200)).body).toMatchObject({ total: expect.any(Number), rows: expect.any(Array) });
    expect((await call('get', '/admin/imported-notes/fractions/history?product=01900000-0000-7000-8000-000000000000').expect(200)).body).toEqual([]);
    const target = { linkId: '01900000-0000-7000-8000-000000000000', branchId: '01900000-0000-7000-8000-000000000000', fraction: 10 };
    expect(codeOf(await call('post', '/admin/imported-notes/fractions').send({ targets: [], reason: 'Teste' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/imported-notes/fractions').send({ targets: [target], reason: 'Teste' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/imported-sales/01900000-0000-7000-8000-000000000000').expect(404))).toBe('FA006');

    // O mesmo arquivo de novo: tudo repetido.
    const again = (await call('post', '/admin/imports').send({ fileName: 'notas.zip', size: content.length }).expect(201)).body as { id: string };
    await call('put', `/admin/imports/${again.id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
    await call('post', `/admin/imports/${again.id}/complete`).expect(200);
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      if (((await call('get', `/admin/imports/${again.id}`).expect(200)).body as Json).status === 'done') break;
    }
    expect(((await call('get', `/admin/imports/${again.id}`).expect(200)).body as Json).totals).toMatchObject({ imported: 0, duplicate: 4 });
  });

  it('as NFC-e entram da mais antiga para a mais recente, e o preço da rede fica o da nota mais recente', async () => {
    const code = `PRC${randomInt(1e9)}`;
    const priced = (emitted: string, price: string) => {
      const k = `${KEY.slice(0, 25)}${String(randomInt(1e9)).padStart(9, '0')}${KEY.slice(34)}`;
      return nfceXml().split(KEY).join(k)
        .replace('<dhEmi>2026-06-10T10:00:00-03:00</dhEmi>', `<dhEmi>${emitted}</dhEmi>`)
        .replace('<cProd>000123</cProd>', `<cProd>${code}</cProd>`).replace('<cEAN>7891234567895</cEAN>', '<cEAN>SEM GTIN</cEAN>')
        .replace('<vUnCom>12.5000000000</vUnCom>', `<vUnCom>${price}</vUnCom>`)
        .replace('<cProd>B-9</cProd>', `<cProd>${code}B</cProd>`);
    };
    // No arquivo, a mais nova vem primeiro.
    const content = zip([
      ['marco/3.xml', priced('2026-03-03T10:00:00-03:00', '10.0000000000')],
      ['marco/1.xml', priced('2026-03-01T10:00:00-03:00', '8.0000000000')],
      ['marco/2.xml', priced('2026-03-02T10:00:00-03:00', '9.0000000000')],
    ]);
    const { id } = (await call('post', '/admin/imports').send({ fileName: 'precos.zip', size: content.length }).expect(201)).body as { id: string };
    await call('put', `/admin/imports/${id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
    await call('post', `/admin/imports/${id}/complete`).expect(200);
    const service = app.get(ImportsService);
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      if (((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).status === 'done') break;
    }
    expect(((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).totals).toMatchObject({ imported: 3, failed: 0 });

    const db = new pg.Client({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432),
      user: 'farmaerp_migrator', password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    await db.connect();
    try {
      const { rows } = await db.query<{ branch: string | null; price: string; from_note: boolean }>(
        `SELECT b.name AS branch, pp.price, pp.imported_sale_id IS NOT NULL AS from_note
           FROM product_price pp JOIN product p ON p.id = pp.product_id LEFT JOIN branch b ON b.id = pp.branch_id
          WHERE p.legacy_code = $1 AND pp.deleted_at IS NULL ORDER BY pp.created_at, pp.id`, [code],
      );
      // Criado pela mais antiga (R$ 8 na rede); depois a de R$ 9 e a de R$ 10, só na rede: nenhuma filial ganha preço.
      expect(rows.map((row) => [row.branch, Number(row.price), row.from_note])).toEqual([
        [null, 8, false], [null, 9, true], [null, 10, true],
      ]);
    } finally {
      await db.end();
    }
  });

  it('aceita os outros formatos compactados (.7z e .tar.gz), reconhecidos pelo conteúdo', async () => {
    const service = app.get(ImportsService);
    const key = () => `${KEY.slice(0, 25)}${String(randomInt(1e9)).padStart(9, '0')}${KEY.slice(34)}`;
    const code = `FMT${randomInt(1e9)}`;
    const note = (k: string) => nfceXml().split(KEY).join(k).replace('<cProd>000123</cProd>', `<cProd>${code}</cProd>`)
      .replace('<cEAN>7891234567895</cEAN>', '<cEAN>SEM GTIN</cEAN>').replace('<cProd>B-9</cProd>', `<cProd>${code}B</cProd>`);
    const sevenZip = (await import('7z-wasm')).default as unknown as (opts: object) => Promise<{
      FS: { writeFile(path: string, data: Uint8Array): void; readFile(path: string): Uint8Array; mkdir(path: string): void };
      callMain(args: string[]): number;
    }>;
    const z = await sevenZip({ print: () => undefined, printErr: () => undefined });
    z.FS.mkdir('/notas');
    z.FS.writeFile('/notas/a.xml', new TextEncoder().encode(note(key())));
    z.FS.writeFile('/notas/b.xml', new TextEncoder().encode(note(key())));
    z.callMain(['a', '-t7z', '-bd', '/n.7z', '/notas']);
    z.callMain(['a', '-ttar', '-bd', '/n.tar', '/notas']);
    z.callMain(['a', '-tgzip', '-bd', '/n.tar.gz', '/n.tar']);
    // O .tar.gz leva notas novas (as do .7z seriam repetidas).
    const z2 = await sevenZip({ print: () => undefined, printErr: () => undefined });
    z2.FS.mkdir('/notas');
    z2.FS.writeFile('/notas/c.xml', new TextEncoder().encode(note(key())));
    z2.callMain(['a', '-ttar', '-bd', '/n.tar', '/notas']);
    z2.callMain(['a', '-tgzip', '-bd', '/n.tar.gz', '/n.tar']);

    for (const [fileName, content, imported] of [
      ['notas.7z', Buffer.from(z.FS.readFile('/n.7z')), 2],
      ['notas.tar.gz', Buffer.from(z2.FS.readFile('/n.tar.gz')), 1],
    ] as const) {
      const { id } = (await call('post', '/admin/imports').send({ fileName, size: content.length }).expect(201)).body as { id: string };
      await call('put', `/admin/imports/${id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
      await call('post', `/admin/imports/${id}/complete`).expect(200);
      for (let i = 0; i < 20; i += 1) {
        await service.tick();
        if (((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).status === 'done') break;
      }
      expect([fileName, ((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).totals])
        .toEqual([fileName, expect.objectContaining({ imported, failed: 0, models: { '65': imported } })]);
    }
    // Nome que não é de arquivo compactado não entra.
    expect(codeOf(await call('post', '/admin/imports').send({ fileName: 'notas.exe', size: 10 }).expect(422))).toBe('FA740');
  });

  it('NFC-e de empresa nova espera; a plataforma cria pela API e a rotina põe a nota', async () => {
    const cnpj = randomCnpj();
    const key = `${KEY.slice(0, 6)}${cnpj}${KEY.slice(20, 25)}${String(randomInt(1e9)).padStart(9, '0')}${KEY.slice(34)}`;
    const content = zip([['nova/nota.xml', nfceXml().split(KEY).join(key).replace('<CNPJ>11222333000181</CNPJ>', `<CNPJ>${cnpj}</CNPJ>`)
      .replace('<cProd>000123</cProd>', `<cProd>NOVA${randomInt(1e9)}</cProd>`).replace('<cProd>B-9</cProd>', `<cProd>NOVB${randomInt(1e9)}</cProd>`)
      .replace('<cEAN>7891234567895</cEAN>', '<cEAN>SEM GTIN</cEAN>')]]);
    const { id } = (await call('post', '/admin/imports').send({ fileName: 'nova.zip', size: content.length }).expect(201)).body as { id: string };
    await call('put', `/admin/imports/${id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
    await call('post', `/admin/imports/${id}/complete`).expect(200);
    const service = app.get(ImportsService);
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      if (((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).status === 'done') break;
    }
    const report = (await call('get', `/admin/imports/${id}`).expect(200)).body as Json;
    expect(report).toMatchObject({ totals: { waiting: 1, imported: 0 }, waiting: [{ cnpj, status: 'pending', notes: 1 }] });

    // Só o administrador da plataforma vê e decide.
    expect(codeOf(await call('get', '/platform/import-issuers', OPERATOR).expect(403))).toBe('FA002');
    const pending = ((await call('get', '/platform/import-issuers').expect(200)).body as Json[]).find((row) => row.cnpj === cnpj);
    expect(pending).toMatchObject({ kind: 'company', name: 'DROGARIA ANTIGA LTDA', notes: 1 });
    const path = `/platform/import-issuers/${pending?.id as string}/decision`;
    expect(codeOf(await call('post', path).send({ decision: 'talvez' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path).send({ decision: 'create', taxRegime: 7 }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path, OPERATOR).send({ decision: 'create' }).expect(403))).toBe('FA002');
    expect((await call('post', path).send({ decision: 'create', tradeName: 'Nova Unidade', taxRegime: 1 }).expect(201)).body)
      .toMatchObject({ status: 'created', notes: 1 });
    expect(codeOf(await call('post', path).send({ decision: 'refuse' }).expect(409))).toBe('FA758');

    // A rotina põe a nota liberada; o relatório e a conta mudam.
    expect(await service.processReleased()).toBeGreaterThanOrEqual(1);
    const after = (await call('get', `/admin/imports/${id}`).expect(200)).body as Json;
    expect(after).toMatchObject({ totals: { waiting: 0, imported: 1 }, waiting: [] });
    expect(await service.processReleased()).toBe(0);
  });

  it('arquivo que não é compactado (ou está quebrado) termina com falha e o motivo', async () => {
    const content = Buffer.from('não é um zip');
    const { id } = (await call('post', '/admin/imports').send({ fileName: 'quebrado.zip', size: content.length }).expect(201)).body as { id: string };
    await call('put', `/admin/imports/${id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
    await call('post', `/admin/imports/${id}/complete`).expect(200);
    const service = app.get(ImportsService);
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      if (((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).status !== 'queued') break;
    }
    expect((await call('get', `/admin/imports/${id}`).expect(200)).body).toMatchObject({ status: 'failed', error: 'Arquivo compactado inválido ou corrompido.' });
  });

  describe('falha no meio do arquivo', () => {
    const start = async (keys: string[]) => {
      const code = `F${randomInt(1e9)}`;
      const content = zip(keys.map((k, i) => [`n${i}.xml`, nfceXml().split(KEY).join(k).replace('<cProd>000123</cProd>', `<cProd>${code}</cProd>`)]));
      const { id } = (await call('post', '/admin/imports').send({ fileName: 'notas.zip', size: content.length }).expect(201)).body as { id: string };
      await call('put', `/admin/imports/${id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
      await call('post', `/admin/imports/${id}/complete`).expect(200);
      return id;
    };
    /** O banco responde com o erro na nota escolhida. */
    const breakNote = (key: string, code: string) => {
      const database = app.get(DatabaseService);
      const original = database.withContext.bind(database);
      return vi.spyOn(database, 'withContext').mockImplementation((fn, options) =>
        original((client) => fn({
          query: ((sql: string, params?: unknown[]) =>
            sql.includes('app.import_nfce(') && String(params?.[2]).includes(key)
              ? Promise.reject(Object.assign(new Error('falha simulada'), { code }))
              : (client.query as (text: string, values?: unknown[]) => unknown)(sql, params)) as never,
        }), options));
    };
    const run = async (id: string) => {
      for (let i = 0; i < 20; i += 1) {
        await app.get(ImportsService).tick();
        if (((await call('get', `/admin/imports/${id}`).expect(200)).body as Json).status !== 'queued') break;
      }
      return (await call('get', `/admin/imports/${id}`).expect(200)).body as Json;
    };
    const migrator = async (sql: string, params: unknown[]) => {
      const db = new pg.Client({
        host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
        password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
      });
      await db.connect();
      await db.query(sql, params).finally(() => db.end());
    };
    const keys = () => [0, 1].map(() => Array.from({ length: 44 }, () => randomInt(10)).join(''));

    it('nota recusada pelo banco vira falha no relatório, e as outras entram', async () => {
      const [bad, good] = keys();
      const id = await start([bad, good]);
      const spy = breakNote(bad, 'FA226');
      const report = await run(id).finally(() => spy.mockRestore());
      expect(report).toMatchObject({ status: 'done', totals: { imported: 1, failed: 1 } });
      expect(JSON.stringify(report)).toContain('FA743');
    });

    it('banco fora do ar não acusa o arquivo: espera e depois continua', async () => {
      const [first, second] = keys();
      const id = await start([first, second]);
      for (const code of ['57P01', 'ECONNREFUSED', '40P01']) {
        const spy = breakNote(second, code);
        const report = await run(id).finally(() => spy.mockRestore());
        expect(report).toMatchObject({ status: 'processing', error: null });
        await migrator("UPDATE document_import SET locked_until = now() - interval '1 minute' WHERE id = $1", [id]);
      }
      expect(await run(id)).toMatchObject({ status: 'done', totals: { imported: 1, duplicate: 1, failed: 0 } });
    });
  });

  it('Plataforma: o administrador escolhe o cliente e o arquivo entra no grupo dele, com o mesmo relatório', async () => {
    const tag = randomInt(1e9);
    const tenant = (await call('post', '/platform/tenants').send({
      groupName: `Cliente importação ${tag}`, cnpj: randomCnpj(), legalName: 'Cliente Importação Ltda', tradeName: 'Cliente Importação',
      branch: { name: 'Matriz', state: 'SP', city: 'Campinas' },
      admin: { name: 'Dono do cliente', email: `dono-${tag}@cliente.test` },
    }).expect(201)).body as { groupId: string };
    const content = zip([['leia-me.txt', 'arquivo que não é nota']]);

    // Quem não é administrador da plataforma não escolhe cliente; cliente que não existe é recusado.
    expect(codeOf(await call('post', '/platform/imports', OPERATOR).send({ groupId: tenant.groupId, fileName: 'c.zip', size: content.length }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/platform/imports').send({ groupId: '01900000-0000-7000-8000-000000000000', fileName: 'c.zip', size: content.length }).expect(404))).toBe('FA006');
    expect(codeOf(await call('post', '/platform/imports').send({ fileName: 'c.zip', size: content.length }).expect(422))).toBe('FA005');

    const { id } = (await call('post', '/platform/imports').send({ groupId: tenant.groupId, fileName: 'cliente.zip', size: content.length }).expect(201)).body as { id: string };
    await call('put', `/platform/imports/${id}/parts/1`).set('Content-Type', 'application/octet-stream').send(content).expect(200);
    await call('post', `/platform/imports/${id}/complete`).expect(200);
    const service = app.get(ImportsService);
    for (let i = 0; i < 20; i += 1) {
      await service.tick();
      if (((await call('get', `/platform/imports/${id}`).expect(200)).body as Json).status === 'done') break;
    }
    expect((await call('get', `/platform/imports/${id}`).expect(200)).body).toMatchObject({ status: 'done', totals: { entries: 1, ignored: 1 } });

    // Aparece na lista do cliente, e não na do grupo de quem enviou; o operador não abre pela Plataforma.
    expect(((await call('get', `/platform/imports?groupId=${tenant.groupId}`).expect(200)).body as Json[]).map((row) => row.id)).toContain(id);
    expect(((await call('get', '/admin/imports').expect(200)).body as Json[]).map((row) => row.id)).not.toContain(id);
    expect(codeOf(await call('get', `/admin/imports/${id}`).expect(404))).toBe('FA006');
    expect(codeOf(await call('get', `/platform/imports/${id}`, OPERATOR).expect(403))).toBe('FA002');
  });
});
