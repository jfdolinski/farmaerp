// Rotas de produtos contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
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
const CNPJ_CENTRO = '11222333000181';
const TYPE = 'application/vnd.suri.credit-import+json';

function cpf(): string {
  const digits = Array.from({ length: 9 }, () => randomInt(10));
  for (const n of [9, 10]) {
    const sum = digits.reduce((total, digit, i) => total + digit * (n + 1 - i), 0);
    digits.push(((sum * 10) % 11) % 10);
  }
  return digits.join('');
}

describe('importação do crediário contra o banco real', () => {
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


  const header =
    'cnpj_filial;clientes_id;nome;cpf;data_nasc;data_emissao;codigo_produto;quantidade_produto;valor_unitario;valor_total;numero_nota_fiscal;data_vencimento;;;';
  /** Arquivo com dois clientes sem CPF e três notas, com números novos a cada teste. */
  const file = () => {
    const tag = randomBytes(3).toString('hex');
    const lines = [
      header,
      `${CNPJ_CENTRO};A${tag};CLIENTE UM;;1899-12-30;25/01/2023 00:00;X${tag};1;13,5;13,5;${tag}1;01/02/2023;;;`,
      `${CNPJ_CENTRO};A${tag};CLIENTE UM;;1899-12-30;25/01/2023 00:00;Y${tag};2;2,7;5,4;${tag}1;01/02/2023;;;`,
      `${CNPJ_CENTRO};B${tag};CLIENTE DOIS;;1970-02-03;10/12/2026 09:15;X${tag};1;20;20;${tag}2;10/01/2027;;;`,
      `${CNPJ_CENTRO};B${tag};CLIENTE DOIS;;1970-02-03;11/12/2026 00:00;X${tag};1;7,25;7,25;${tag}3;10/01/2027;;;`,
      '',
    ];
    return { tag, csv: lines.join('\r\n') };
  };
  const send = (path: string, body: object, email = ADMIN) => call('post', path, email).set('Content-Type', TYPE).send(JSON.stringify(body));

  it('prévia pede a escolha, importa com ela e não duplica na segunda vez', async () => {
    const { tag, csv } = file();
    const preview = (await send('/admin/credit-import/preview', { csv }).expect(200)).body as Json;
    expect(preview).toMatchObject({ applied: false, branch_id: BRANCH_CENTRO, lines: 4, notes: 3, unresolved: 2, unknown_products: 2 });
    expect((await send('/admin/credit-import', { csv }).expect(422)).body).toMatchObject({ code: 'FA338' });

    // Um cliente já cadastrado e outro pelo CPF digitado.
    const existing = (await call('post', '/admin/customers').send({ personType: 'individual', document: cpf(), name: 'Cliente da escolha' }).expect(201)).body as Json;
    const choices = { [`A${tag}`]: { customerId: existing.id }, [`B${tag}`]: { document: cpf() } };
    const done = (await send('/admin/credit-import', { csv, choices }).expect(200)).body as Json;
    expect(done).toMatchObject({ applied: true, notes_new: 3, amount_new: 46.15, unresolved: 0 });
    const again = (await send('/admin/credit-import', { csv }).expect(200)).body as Json;
    expect(again).toMatchObject({ notes_new: 0, notes_existing: 3, unresolved: 0 });

    // A nota aparece no crediário do cliente, com o número da nota.
    const credit = (await call('get', `/admin/credit/customers/${existing.id}`).expect(200)).body as Json;
    expect((credit.installments as Json[]).some((row) => row.sale_code === `NF ${tag}1` && row.legacy === true)).toBe(true);
  });

  it('arquivo fora do formato responde FA341 com a linha, e quem não tem a permissão FA002', async () => {
    const { csv } = file();
    const broken = csv.replace(';13,5;13,5;', ';treze;13,5;');
    expect((await send('/admin/credit-import/preview', { csv: broken }).expect(422)).body).toMatchObject({ code: 'FA341' });
    expect((await send('/admin/credit-import/preview', { csv: 'a;b\r\n1;2' }).expect(422)).body).toMatchObject({ code: 'FA341' });
    expect((await send('/admin/credit-import/preview', { csv, choices: { x: { customerId: 'nada' } } }).expect(422)).body).toMatchObject({ code: 'FA005' });
    expect((await send('/admin/credit-import/preview', { csv }, MANAGER).expect(403)).body).toMatchObject({ code: 'FA002' });
  });
});
