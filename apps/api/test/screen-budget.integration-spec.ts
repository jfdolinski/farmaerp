// Limite de tempo e de tamanho das telas mais pesadas, com volume: cada consulta que a tela faz
// tem de responder em até 2 s e com até 2 MB. Pega cedo a consulta que cresce com o quadrado
// (a aba Preços da nota já mandou 17 MB e levou 9 s com 300 itens da mesma família de preço).
// Tela pesada nova entra aqui antes de ser publicada.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { buildNfe, testCnpj, testGtin } from './nfe-fixture.js';

/** A máquina do CI é mais lenta que a homologação; a retaguarda corta a chamada em 10 s. */
const LIMIT_MS = 2000;
const LIMIT_BYTES = 2 * 1024 * 1024;
const ITEMS = 300;
const CENTRO_CNPJ = '11222333000181';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('limite de tempo das telas com volume', () => {
  let app: INestApplication<App>;
  let token: string;
  let invoiceId: string;
  let reviewId: string;

  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${token}`);
  /** A consulta responde 200 dentro do tempo e do tamanho (a melhor de três, para não medir o aquecimento). */
  async function within(label: string, path: string) {
    let best = Infinity;
    let bytes = 0;
    for (let i = 0; i < 3; i += 1) {
      const start = performance.now();
      const response = await call('get', path);
      best = Math.min(best, performance.now() - start);
      expect(response.status, `${label}: ${JSON.stringify(response.body).slice(0, 200)}`).toBe(200);
      bytes = Buffer.byteLength(JSON.stringify(response.body));
    }
    expect(best, `${label} levou ${Math.round(best)} ms`).toBeLessThan(LIMIT_MS);
    expect(bytes, `${label} respondeu ${Math.round(bytes / 1024)} KB`).toBeLessThan(LIMIT_BYTES);
  }
  const DETAIL = ['', '/correction', '/checkin', '/payable', '/prices', '/operation-confirmation', '/operations'];
  /** As sete consultas da tela da nota, uma a uma e todas juntas, como a tela faz. */
  async function invoiceScreen(label: string, id: string) {
    for (const part of DETAIL) await within(`${label} ${part || '(nota)'}`, `/admin/purchase-invoices/${id}${part}`);
    const start = performance.now();
    await Promise.all(DETAIL.map((part) => call('get', `/admin/purchase-invoices/${id}${part}`).expect(200)));
    const all = performance.now() - start;
    expect(all, `${label}: as sete consultas juntas levaram ${Math.round(all)} ms`).toBeLessThan(LIMIT_MS);
  }

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    const login = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
      .send({ email: 'admin@farmaerp.test', password: 'farmaerp-dev-123' }).expect(200);
    token = (login.body as Json).token as string;

    // Nota de 300 itens: importada, cada item ligado por "duplicar cadastro" (as cópias ficam na mesma
    // família de preço da origem, o pior caso da aba Preços), conferida e lançada.
    const emitterCnpj = testCnpj();
    const pool = Array.from({ length: ITEMS }, (_, i) => ({
      code: `VOL-${i + 1}`, ean: testGtin(), description: `MEDICAMENTO DE VOLUME ${i + 1} 500MG 30 CPR`, quantity: '12.0000', value: '120.00',
    }));
    const send = () => call('post', '/admin/purchase-invoices').set('Content-Type', 'application/xml')
      .send(buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj, emitterName: 'DISTRIBUIDORA DE VOLUME LTDA', items: pool }).xml);
    invoiceId = ((await send().expect(201)).body as Json).id as string;
    const items = ((await call('get', `/admin/purchase-invoices/${invoiceId}`).expect(200)).body as Json).items as Json[];
    expect(items).toHaveLength(ITEMS);
    for (const item of items) await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    await call('post', `/admin/purchase-invoices/${invoiceId}/checkin/by-invoice`).send({}).expect(200);
    // Confirmar o contas a pagar já lança a nota.
    await call('post', `/admin/purchase-invoices/${invoiceId}/payable`).send({}).expect(200);
    // A mesma nota de novo, com os produtos já conhecidos: fica em revisão, com histórico de custo.
    reviewId = ((await send().expect(201)).body as Json).id as string;
  }, 300_000);

  afterAll(async () => {
    await app.close();
  });

  it('entrada de mercadoria: nota de 300 itens lançada', async () => {
    await invoiceScreen('nota lançada', invoiceId);
    const prices = (await call('get', `/admin/purchase-invoices/${invoiceId}/prices`).expect(200)).body as Json;
    expect(prices.items).toHaveLength(ITEMS);
  }, 120_000);

  it('entrada de mercadoria: nota de 300 itens em revisão', async () => {
    await invoiceScreen('nota em revisão', reviewId);
  }, 120_000);

  it('entrada de mercadoria: lista e preços pendentes', async () => {
    await within('painel da entrada', '/admin/purchase-entry-panel');
    await within('resumos aguardando ciência', '/admin/purchase-summaries');
    await within('cartas de correção', '/admin/purchase-corrections');
    await within('preços pendentes', '/admin/purchase-prices/pending');
  }, 120_000);

  it('produtos, estoque, contas a pagar e painel', async () => {
    const today = new Date().toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
    const monthStart = `${today.slice(0, 8)}01`;
    await within('lista de produtos', '/admin/products?q=MEDICAMENTO');
    await within('saldo de estoque', '/admin/stock');
    await within('contas a pagar', '/admin/payables?status=open');
    await within('painel', `/admin/dashboard?from=${monthStart}&to=${today}`);
  }, 120_000);
});
