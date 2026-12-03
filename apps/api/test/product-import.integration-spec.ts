// Importação do cadastro de produtos pela API contra o banco real: modelo, conferência, gravação,
// linhas com erro (com o código do catálogo) e permissão.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

function gtin(): string {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base.split('').reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

describe('importação de produtos contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const tag = randomBytes(4).toString('hex').toUpperCase();
  const send = (path: string, csv: string, email = ADMIN) =>
    request(app.getHttpServer()).post(path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`)
      .set('Content-Type', 'text/csv').send(csv);
  const get = (path: string) =>
    request(app.getHttpServer()).get(path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(ADMIN)}`);

  beforeAll(async () => {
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
  });

  it('entrega o modelo da planilha', async () => {
    const response = await get('/admin/products/import/model').expect(200);
    expect(response.headers['content-type']).toContain('text/csv');
    expect(response.text).toContain('Código anterior;Código de barras;Descrição;Departamento;Fabricante;Preço de custo;Margem (markup %);Preço de venda');
  });

  it('confere sem gravar, grava, e a segunda vez não muda nada', async () => {
    const barcode = gtin();
    const csv =
      'Código anterior;Código de barras;Descrição;Departamento;Fabricante;Preço de custo;Margem (markup %);Preço de venda\r\n' +
      `${tag}-1;${barcode};Produto importado ${tag} um;Depto ${tag};Fabricante ${tag};"4,50";100%;R$ 9,00\r\n` +
      `${tag}-2;;Produto importado ${tag} dois;Depto ${tag};;2,00;50;\r\n`;

    const preview = (await send('/admin/products/import/preview', csv).expect(200)).body as Json;
    expect(preview).toMatchObject({ applied: false, header: true, total: 2, created: 2, updated: 0, failed: 0, errors: [] });
    expect(((await get(`/admin/products?q=${encodeURIComponent(`importado ${tag}`)}`).expect(200)).body as Json[]).length).toBe(0);

    const applied = (await send('/admin/products/import', csv).expect(200)).body as Json;
    expect(applied).toMatchObject({ applied: true, total: 2, created: 2, updated: 0, unchanged: 0, failed: 0 });
    const found = (await get(`/admin/products?q=${encodeURIComponent(`importado ${tag}`)}`).expect(200)).body as Json[];
    expect(found.length).toBe(2);

    const again = (await send('/admin/products/import', csv).expect(200)).body as Json;
    expect(again).toMatchObject({ created: 0, updated: 0, unchanged: 2, failed: 0 });

    // Só o preço de uma linha: atualiza um produto.
    const change = (await send('/admin/products/import', `Código;Preço de venda\n${tag}-2;3,50\n`).expect(200)).body as Json;
    expect(change).toMatchObject({ created: 0, updated: 1, unchanged: 0, failed: 0 });
  });

  it('linha com erro vem com a linha, o código anterior e a mensagem do catálogo; as boas entram', async () => {
    const repeated = gtin();
    const csv =
      'Código anterior;Código de barras;Descrição;Preço de venda\n' +
      `;;Sem código ${tag};1,00\n` +
      `${tag}-9;;;1,00\n` +
      `${tag}-8;;Preço ruim ${tag};abc\n` +
      `${tag}-6;${repeated};Linha boa ${tag};1,00\n` +
      `${tag}-7;${repeated};Barras de outro produto ${tag};1,00\n`;
    const result = (await send('/admin/products/import', csv).expect(200)).body as Json;
    expect(result).toMatchObject({ total: 5, created: 1, failed: 4 });
    const errors = result.errors as Json[];
    expect(errors.map((e) => [e.line, e.legacyCode, e.code])).toEqual([
      [2, '', 'FA530'], [3, `${tag}-9`, 'FA531'], [4, `${tag}-8`, 'FA532'], [6, `${tag}-7`, expect.stringMatching(/^FA\d{3}$/)],
    ]);
    expect(errors[2].field).toBe('Preço de venda');
    expect(errors[3].code).not.toBe('FA000');
    for (const error of errors) expect(typeof error.message).toBe('string');
  });

  it('recusa planilha vazia e quem não pode cadastrar produto', async () => {
    expect(((await send('/admin/products/import', ' ').expect(422)).body as Json).code).toBe('FA005');
    expect(((await send('/admin/products/import/preview', `${tag}-X;;Produto;;;;;1,00\n`, OPERATOR).expect(403)).body as Json).code).toBe('FA002');
  });
});
