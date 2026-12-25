// Formas de pagamento pela API contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('formas de pagamento contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  beforeAll(async () => {
    const destination = new Writable({ write(_chunk: Buffer, _encoding, callback) { callback(); } });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('o administrador cadastra, lista, altera e vê o histórico; repetido e inválido dão o código certo', async () => {
    const name = `Crédito Integração ${randomInt(1e6)}`;
    const data = { name, kind: 'credit_card', card_brand: 'Visa', asks_authorization: true, fee_percent: 2.5, settlement_days: 30, position: 22 };
    const { id } = (await call('post', '/admin/payment-forms').send(data).expect(201)).body as { id: string };
    expect(codeOf(await call('post', '/admin/payment-forms').send(data).expect(409))).toBe('FA016');
    expect(codeOf(await call('post', '/admin/payment-forms').send({ ...data, name: `${name} 2`, kind: 'cash' }).expect(422))).toBe('FA017');
    expect(codeOf(await call('post', '/admin/payment-forms').send({ ...data, fee_percent: '2,5' }).expect(422))).toBe('FA017');
    expect(codeOf(await call('post', '/admin/payment-forms').send({ ...data, active: 'sim' }).expect(422))).toBe('FA017');
    expect(codeOf(await call('post', '/admin/payment-forms').send([]).expect(422))).toBe('FA005');

    const forms = (await call('get', '/admin/payment-forms').expect(200)).body as Json[];
    expect(forms.find((f) => f.id === id)).toMatchObject({ name: name.toUpperCase(), kind: 'credit_card', card_brand: 'Visa', used: false, can_manage: true });
    expect(forms.map((f) => f.kind)).toEqual(expect.arrayContaining(['cash', 'pix', 'cashback']));

    await call('put', `/admin/payment-forms/${id}`).send({ ...data, active: false }).expect(200);
    expect(((await call('get', '/admin/payment-forms').expect(200)).body as Json[]).some((f) => f.id === id)).toBe(false);
    expect(((await call('get', '/admin/payment-forms?inativas=1').expect(200)).body as Json[]).find((f) => f.id === id))
      .toMatchObject({ active: false });
    const history = (await call('get', `/admin/payment-forms/${id}/history`).expect(200)).body as Json[];
    expect(history.map((h) => h.kind)).toEqual(['deactivated', 'created']);
    expect(codeOf(await call('put', '/admin/payment-forms/nada').send(data).expect(422))).toBe('FA005');
  });

  it('cupom de conferência automático: liga e desliga pela forma; fora de booleano dá FA017', async () => {
    const name = `Conferência Integração ${randomInt(1e6)}`;
    const data = { name, kind: 'debit_card', auto_print_check_coupon: true };
    const { id } = (await call('post', '/admin/payment-forms').send(data).expect(201)).body as { id: string };
    const listed = async () => ((await call('get', '/admin/payment-forms').expect(200)).body as Json[]).find((f) => f.id === id);
    expect(await listed()).toMatchObject({ auto_print_check_coupon: true });
    await call('put', `/admin/payment-forms/${id}`).send({ ...data, auto_print_check_coupon: false }).expect(200);
    expect(await listed()).toMatchObject({ auto_print_check_coupon: false });
    await call('put', `/admin/payment-forms/${id}`).send({ ...data, in_cash_closing: false }).expect(200);
    expect(await listed()).toMatchObject({ in_cash_closing: false });
    await call('put', `/admin/payment-forms/${id}`).send({ ...data, in_cash_closing: true }).expect(200);
    expect(codeOf(await call('put', `/admin/payment-forms/${id}`).send({ ...data, auto_print_check_coupon: 'sim' }).expect(422))).toBe('FA017');
  });

  it('impressão do cupom: automática por padrão; perguntar e não imprimir pela forma; fora das opções dá FA017', async () => {
    const name = `Impressão Integração ${randomInt(1e6)}`;
    const data = { name, kind: 'debit_card' };
    const { id } = (await call('post', '/admin/payment-forms').send(data).expect(201)).body as { id: string };
    const listed = async () => ((await call('get', '/admin/payment-forms').expect(200)).body as Json[]).find((f) => f.id === id);
    expect(await listed()).toMatchObject({ receipt_print: 'automatic' });
    for (const mode of ['ask', 'none', 'automatic']) {
      await call('put', `/admin/payment-forms/${id}`).send({ ...data, receipt_print: mode }).expect(200);
      expect(await listed()).toMatchObject({ receipt_print: mode });
    }
    for (const invalid of ['sempre', true, null]) {
      expect(codeOf(await call('put', `/admin/payment-forms/${id}`).send({ ...data, receipt_print: invalid }).expect(422))).toBe('FA017');
    }
  });

  it('Pix por QR Code por filial: guarda as contas limpas; conta inválida dá FA017', async () => {
    const name = `Pix QR Integração ${randomInt(1e6)}`;
    const account = { branch_id: null, pix_key: 'Loja@Exemplo.test', pix_name: 'Farmácia Exemplo', pix_city: 'Curitiba' };
    const data = { name, kind: 'pix', pix: [account] };
    const { id } = (await call('post', '/admin/payment-forms').send(data).expect(201)).body as { id: string };
    const forms = (await call('get', '/admin/payment-forms').expect(200)).body as Json[];
    expect(forms.find((f) => f.id === id)?.pix).toEqual([
      { branch_id: null, branch_name: null, pix_key: 'loja@exemplo.test', pix_name: 'FARMACIA EXEMPLO', pix_city: 'CURITIBA' },
    ]);
    for (const pix of [[{ ...account, pix_key: 'sem-arroba' }], [{ ...account, pix_key: 7 }], ['texto'], 'texto']) {
      expect(codeOf(await call('put', `/admin/payment-forms/${id}`).send({ ...data, pix }).expect(422)), JSON.stringify(pix)).toBe('FA017');
    }
  });

  it('quem vê as vendas lista, mas não cadastra; o operador de caixa nem lista', async () => {
    expect(((await call('get', '/admin/payment-forms', MANAGER).expect(200)).body as Json[])[0]).toMatchObject({ can_manage: false });
    expect(codeOf(await call('post', '/admin/payment-forms', MANAGER).send({ name: 'Sem permissão', kind: 'pix' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/payment-forms', OPERATOR).expect(403))).toBe('FA002');
  });
});
