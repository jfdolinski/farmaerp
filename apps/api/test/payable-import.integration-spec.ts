// Importação de contas a pagar contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import {
  AppLogger,
  createPinoLogger,
} from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
type Method = 'get' | 'post';

const BRANCH_CENTRO = '019a0000-0000-7000-8000-000000000005';
const TYPE = 'application/vnd.suri.payable-import+json';

/** CNPJ válido com raiz aleatória. */
function cnpj(): string {
  const digits = [...Array.from({ length: 8 }, () => randomInt(10)), 0, 0, 0, 1];
  for (const weights of [[5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2], [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2]]) {
    const rest = digits.reduce((total, digit, at) => total + digit * weights[at], 0) % 11;
    digits.push(rest < 2 ? 0 : 11 - rest);
  }
  return digits.join('');
}

describe('importação de contas a pagar contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: Method, path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  beforeAll(async () => {
    const destination = new Writable({
      write(_chunk: Buffer, _encoding, callback) {
        callback();
      },
    });
    const moduleFixture = await Test.createTestingModule({
      imports: [AppModule],
    })
      .overrideProvider(AppLogger)
      .useValue(new AppLogger(createPinoLogger(destination)))
      .compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();

    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      const response = await request(app.getHttpServer())
        .post('/auth/login')
        .set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD })
        .expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });


  const TITLES = 'cnpj_fornecedor;nome_fornecedor;numero_documento;vencimento;valor;desconto;acrescimo;taxa_boleto';
  const send = (path: string, body: object, email = ADMIN) => call('post', path, email).set('Content-Type', TYPE).send(JSON.stringify(body));

  it('prévia, importação pelo CNPJ e segunda vez sem duplicar', async () => {
    const supplier = cnpj();
    const csv = [
      TITLES,
      `${supplier};Fornecedor do arquivo ltda;bol-1;25/01/2027;1.234,56;10,00;;3,50`,
      `${supplier};Fornecedor do arquivo ltda;bol-2;25/02/2027;90,00;;;`,
      `123;Sem CNPJ;bol-3;25/02/2027;90,00;;;`,
      `${supplier};Fornecedor do arquivo ltda;bol-4;31/02/2027;dez;;;`,
      '',
    ].join('\r\n');
    const preview = (await send('/admin/payable-import/preview', { branch: BRANCH_CENTRO, csv }).expect(200)).body as Json;
    expect(preview).toMatchObject({ applied: false, lines: 4, new: 2, existing: 0, refused: 2, suppliers_new: 1, amount_new: 1318.06 });
    expect((preview.rows as Json[]).map((row) => [row.line, row.status, row.reason])).toEqual([
      [2, 'new', null], [3, 'new', null], [4, 'refused', 'cnpj'], [5, 'refused', 'due_date'],
    ]);
    const listed = async () =>
      (((await call('get', '/admin/payables?status=all&origin=invoice').expect(200)).body as Json).rows as Json[]).filter((row) => row.supplier_name === 'FORNECEDOR DO ARQUIVO LTDA' && (row.number === 'BOL-1' || row.number === 'BOL-2') && row.due_date.startsWith('2027-'));
    const before = (await listed()).length;

    expect((await send('/admin/payable-import', { branch: BRANCH_CENTRO, csv }).expect(200)).body).toMatchObject({ applied: true, new: 2, refused: 2, suppliers_new: 1 });
    const rows = await listed();
    expect(rows.length).toBe(before + 2);
    expect(rows.find((row) => row.number === 'BOL-1' && row.amount === 1234.56)).toMatchObject({ is_import: true, invoice_id: null, balance: 1228.06, can_merge: true });

    expect((await send('/admin/payable-import', { branch: BRANCH_CENTRO, csv }).expect(200)).body).toMatchObject({ new: 0, existing: 2, refused: 2, suppliers_new: 0 });
    expect((await listed()).length).toBe(before + 2);
  });

  it('arquivo fora do formato responde FA389, e quem não tem a permissão FA002', async () => {
    const csv = `${TITLES}\r\n${cnpj()};Fornecedor;1;25/01/2027;10,00`;
    expect((await send('/admin/payable-import/preview', { branch: BRANCH_CENTRO, csv: 'a;b\r\n1;2' }).expect(422)).body).toMatchObject({ code: 'FA389' });
    expect((await send('/admin/payable-import/preview', { branch: BRANCH_CENTRO, csv: `${TITLES}\r\n` }).expect(422)).body).toMatchObject({ code: 'FA389' });
    expect((await send('/admin/payable-import/preview', { branch: BRANCH_CENTRO, csv: '' }).expect(422)).body).toMatchObject({ code: 'FA389' });
    expect((await send('/admin/payable-import/preview', { branch: 'centro', csv }).expect(422)).body).toMatchObject({ code: 'FA005' });
    expect((await send('/admin/payable-import/preview', { branch: BRANCH_CENTRO, csv }, MANAGER).expect(403)).body).toMatchObject({ code: 'FA002' });
    expect((await send('/admin/payable-import', { branch: BRANCH_CENTRO, csv }, OPERATOR).expect(403)).body).toMatchObject({ code: 'FA002' });
    await request(app.getHttpServer()).post('/admin/payable-import').set('X-Forwarded-For', newIp()).set('Content-Type', TYPE).send(JSON.stringify({ branch: BRANCH_CENTRO, csv })).expect(401);
  });
});
