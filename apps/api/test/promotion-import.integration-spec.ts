// Importação de promoções pela API contra o banco real: modelo, conferência, gravação, linhas com
// erro (com o código do catálogo) e permissão.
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

/** Dia de hoje e seguintes no horário de Brasília, em dd/mm/aaaa (como na planilha). */
function day(offset = 0): string {
  const [year, month, date] = new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10).split('-');
  return `${date}/${month}/${year}`;
}

describe('importação de promoções contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const tag = randomBytes(4).toString('hex').toUpperCase();
  const send = (path: string, csv: string, email = ADMIN) =>
    request(app.getHttpServer()).post(path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`)
      .set('Content-Type', 'text/csv').send(csv);
  const get = (path: string) =>
    request(app.getHttpServer()).get(path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(ADMIN)}`);
  const promotionsOf = async (name: string) =>
    ((await get('/admin/discount-rules').expect(200)).body as Json[]).filter((row) => row.target_name === name.toUpperCase());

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

  it('entrega o modelo com as colunas da planilha', async () => {
    const response = await get('/admin/discount-rules/import/model').expect(200);
    expect(response.headers['content-type']).toContain('text/csv');
    expect(response.text).toContain('codigo_barras;nome_produto;vlr_promocao;data_inicio;data_final');
  });

  it('confere sem gravar, grava a promoção de preço fixo, e a linha com erro volta com o motivo', async () => {
    const barcode = gtin();
    const name = `Produto promoção ${tag}`;
    await send('/admin/products/import', `Código anterior;Código de barras;Descrição;Preço de venda\n${tag}-P;${barcode};${name};10,00\n`)
      .expect(200);
    const csv =
      'codigo_barras;nome_produto;vlr_promocao;data_inicio;data_final\r\n' +
      `${barcode};${name};7,90;${day(0)};${day(10)}\r\n` +
      `0000000000000;Não existe;5,00;${day(0)};${day(10)}\r\n` +
      `${barcode};${name};5,00;${day(5)};${day(1)}\r\n`;

    const preview = (await send('/admin/discount-rules/import/preview', csv).expect(200)).body as Json;
    expect(preview).toMatchObject({ applied: false, header: true, total: 3, created: 1, failed: 2 });
    expect(await promotionsOf(name)).toHaveLength(0);

    const applied = (await send('/admin/discount-rules/import', csv).expect(200)).body as Json;
    expect(applied).toMatchObject({ applied: true, created: 1, replaced: 0, failed: 2, warnings: [] });
    expect((applied.errors as Json[]).map((e) => [e.line, e.barcode, e.name, e.code])).toEqual([
      [3, '0000000000000', 'Não existe', 'FA563'], [4, barcode, name, 'FA565'],
    ]);
    const [saved] = await promotionsOf(name);
    expect(saved).toMatchObject({ kind: 'promotion', level: 'product', stacking: 'exclusive', branch_id: null, status: 'active' });
    expect(Number(saved.promo_price)).toBe(7.9);

    const again = (await send('/admin/discount-rules/import', csv).expect(200)).body as Json;
    expect(again).toMatchObject({ created: 0, replaced: 0, unchanged: 1 });
  });

  it('recusa planilha vazia, filial inválida e quem não pode mexer em descontos', async () => {
    const line = `7891234567895;Produto;5,00;${day(0)};${day(1)}\n`;
    expect(((await send('/admin/discount-rules/import', ' ').expect(422)).body as Json).code).toBe('FA005');
    expect(((await send('/admin/discount-rules/import/preview?filial=abc', line).expect(422)).body as Json).code).toBe('FA005');
    expect(((await send('/admin/discount-rules/import/preview', line, OPERATOR).expect(403)).body as Json).code).toBe('FA002');
  });
});
