// Importação e conferência de notas contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt, randomUUID } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { DatabaseService } from './../src/database.service.js';
import { CorrectionMailService } from './../src/mail/correction-mail.service.js';
import { close, fakeSmtp, listen } from './fake-mail.js';
import { buildNfe, testCnpj, testGtin } from './nfe-fixture.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO_CNPJ = '11222333000181';
const SUL_CNPJ = '11222333000262';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any


describe('notas de compra contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'patch' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const send = (xml: string, email = ADMIN) => call('post', '/admin/purchase-invoices', email).set('Content-Type', 'application/xml').send(xml);
  /** Conferência (check-in) batendo com a nota, como a tela faz antes de lançar. */
  const checkIn = async (invoiceId: string) => {
    const detail = (await call('get', `/admin/purchase-invoices/${invoiceId}`).expect(200)).body as { items: { id: string; quantity: string }[] };
    const view = (await call('get', `/admin/purchase-invoices/${invoiceId}` + '/checkin').expect(200)).body as { items: { item_id: string; fraction: number }[] };
    const fraction = new Map(view.items.map((it) => [it.item_id, it.fraction]));
    await call('post', `/admin/purchase-invoices/${invoiceId}` + '/checkin')
      .send({ counts: detail.items.map((it) => ({ itemId: it.id, stockQuantity: Math.round(Number(it.quantity) * (fraction.get(it.id) ?? 1) * 1000) / 1000 })) }).expect(200);
  };
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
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

  it('as conexões da API não usam o JIT do PostgreSQL', async () => {
    // Com o JIT, as consultas desta tela gastavam até 1,3 s compilando antes de rodar em milissegundos.
    const jit = await app.get(DatabaseService).withContext(async (client) => (await client.query<{ jit: string }>('SHOW jit')).rows[0].jit, { worker: 'mail' });
    expect(jit).toBe('off');
  });

  it('sem sessão, responde 401', async () => {
    const server = app.getHttpServer();
    await request(server).get('/admin/purchase-invoices').set('X-Forwarded-For', newIp()).expect(401);
    await request(server).post('/admin/purchase-invoices').set('X-Forwarded-For', newIp()).set('Content-Type', 'application/xml')
      .send(buildNfe({ destCnpj: CENTRO_CNPJ }).xml).expect(401);
  });

  it('importa a nota assinada, mostra na lista e no detalhe, e não aceita de novo', async () => {
    const nfe = buildNfe({
      destCnpj: CENTRO_CNPJ,
      items: [{ code: 'A1', quantity: '3.0000', value: '30.00', batches: [{ number: 'LOTE1', quantity: '3.000', expiresOn: '2028-01-31' }], anvisa: '1000000000001', pmc: '19.90' }],
    });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const list = (await call('get', '/admin/purchase-invoices?status=review').expect(200)).body as Json[];
    expect(list.find((row) => row.id === id)).toMatchObject({ access_key: nfe.key, branch_name: 'LOJA CENTRO', item_count: '1', pending_count: '1' });
    const detail = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(detail).toMatchObject({ access_key: nfe.key, status: 'review', emitter_cnpj: nfe.emitterCnpj, can_manage: true, invoice_total: '30.00' });
    expect(detail.items[0]).toMatchObject({ supplier_code: 'A1', quantity: '3.0000', product_id: null, anvisa_code: '1000000000001', pmc: '19.90' });
    expect(detail.items[0].batches).toEqual([{ number: 'LOTE1', quantity: 3, manufacturedOn: null, expiresOn: '2028-01-31', barcode: null }]);
    expect(codeOf(await send(nfe.xml).expect(409))).toBe('FA929');
  });

  it('o painel da entrada traz os cards, os problemas e a nota com o cabeçalho', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `PAINEL-${randomInt(1e9)}`, ean: testGtin(), quantity: '1.0000', value: '10.00', description: 'ITEM DO PAINEL' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const panel = (await call('get', '/admin/purchase-entry-panel').expect(200)).body as Json;
    expect(panel.cards.for_entry).toBeGreaterThanOrEqual(1);
    expect(Object.keys(panel.problems).sort()).toEqual(['checkin_divergent', 'entry_error', 'issuer_cancelled', 'mismatch', 'not_postable', 'unconfirmed', 'unlinked']);
    expect((panel.rows as Json[]).find((row) => row.id === id)).toMatchObject({
      access_key: nfe.key, branch_name: 'LOJA CENTRO', for_entry: true, source: 'manual', item_count: 1, emitter_cnpj: nfe.emitterCnpj,
    });
    expect(codeOf(await call('get', '/admin/purchase-entry-panel?branch=filial').expect(422))).toBe('FA005');
    await request(app.getHttpServer()).get('/admin/purchase-entry-panel').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('contas a pagar pela API: sugestão, prévia do rateio, confirmação que lança e títulos inválidos', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `PAGAR-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM A PAGAR' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    const before = (await call('get', `/admin/purchase-invoices/${id}/payable`).expect(200)).body as Json;
    expect(before).toMatchObject({ invoice_total: 20, can_confirm: false, confirmed: null });
    expect(['xml', 'suggested']).toContain(before.source);
    await checkIn(id);
    const preview = (await call('get', `/admin/purchase-invoices/${id}/payable/preview?total=22.00`).expect(200)).body as Json;
    expect(preview).toMatchObject({ difference: 2, percent: 10, apportionment: [{ value: 20, adjustment: 2 }] });
    expect(codeOf(await call('get', `/admin/purchase-invoices/${id}/payable/preview?total=abc`).expect(422))).toBe('FA633');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/payable`).send({ titles: [{ dueDate: '2026-12-01', amount: -1 }] }).expect(422))).toBe('FA633');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/payable`).send({ titles: 'x' }).expect(422))).toBe('FA633');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/payable`).send({ titles: [{ dueDate: '2026-12-01', amount: 22, discount: 22 }] }).expect(422))).toBe('FA343');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/post`).expect(409))).toBe('FA634');
    expect((await call('post', `/admin/purchase-invoices/${id}/payable`).send({ titles: [{ number: 'D1', dueDate: '2026-12-20', amount: 22 }] }).expect(200)).body)
      .toEqual({ payable_total: 22, difference: 2, status: 'posted' });
    const after = (await call('get', `/admin/purchase-invoices/${id}/payable`).expect(200)).body as Json;
    expect(after.confirmed).toMatchObject({ payable_total: 22, difference: 2, titles: [{ number: 'D1', due_date: '2026-12-20', amount: 22, discount: 0, bank_fee: 0, amount_due: 22 }] });

    // Contas a pagar: o título aparece, recebe baixa parcial e total, e o estorno devolve o saldo.
    const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
    const titleOf = async () => (((await call('get', '/admin/payables?status=all').expect(200)).body as Json).rows as Json[]).find((r) => r.invoice_id === id) as Json;
    const title = await titleOf();
    expect(title).toMatchObject({ number: 'D1', amount: 22, balance: 22, status: 'open', can_pay: true });
    expect(codeOf(await call('get', '/admin/payables?status=vencido').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/payables?from=ontem').expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/admin/payables/${title.id}/payments`).send({ paidOn: today, principal: 'muito', method: 'pix' }).expect(422))).toBe('FA659');
    expect(codeOf(await call('post', `/admin/payables/${title.id}/payments`).send({ paidOn: today, principal: 30, method: 'pix' }).expect(422))).toBe('FA659');
    expect(codeOf(await call('post', `/admin/payables/${title.id}/payments`, OPERATOR).send({ paidOn: today, principal: 2, method: 'pix' }).expect(403))).toBe('FA002');
    const partial = ((await call('post', `/admin/payables/${title.id}/payments`).send({ paidOn: today, principal: '12.00', interest: 1, method: 'boleto', note: 'Parcela' }).expect(201)).body as Json).id as string;
    expect(await titleOf()).toMatchObject({ status: 'partial', paid: 12, balance: 10, payments: [{ id: partial, paid_amount: 13, method: 'boleto' }] });
    await call('post', `/admin/payables/${title.id}/payments`).send({ paidOn: today, principal: 10, discount: 0.5, method: 'pix' }).expect(201);
    expect(await titleOf()).toMatchObject({ status: 'paid', balance: 0, paid_at: today });
    expect(codeOf(await call('post', `/admin/payables/payments/${partial}/reverse`).send({ reason: 'x' }).expect(422))).toBe('FA302');
    await call('post', `/admin/payables/payments/${partial}/reverse`).send({ reason: 'Baixa em duplicidade' }).expect(200);
    expect(codeOf(await call('post', `/admin/payables/payments/${partial}/reverse`).send({ reason: 'De novo, por engano' }).expect(409))).toBe('FA660');
    expect(await titleOf()).toMatchObject({ status: 'partial', balance: 12 });
    // A aba Financeiro do painel.
    const finance = (await call('get', `/admin/dashboard/finance?from=${today}&to=${today}`).expect(200)).body as Json;
    expect(finance).toMatchObject({ period: { from: today, to: today }, payables: { open: expect.any(Number), paid: { current: expect.any(Number) } }, credit: expect.any(Object) });
    expect(finance.payables.weeks).toHaveLength(8);
    expect(codeOf(await call('get', '/admin/dashboard/finance?from=ontem&to=hoje').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/dashboard/finance?from=${today}&to=${today}&supplier=x`).expect(422))).toBe('FA005');
  });

  it('operação dos itens pela API: conversão do CFOP, escolha à mão e nota sem financeiro', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `OPER-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM DA OPERACAO', cfop: '6949' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const view = async () => (await call('get', `/admin/purchase-invoices/${id}/operations`).expect(200)).body as Json;
    // Sobra de outra execução: sem conversão para o 6949.
    await call('put', '/admin/fiscal/cfop-entry-map').send({ supplierCfop: '6949', entryCfop: null }).expect(200);
    const first = await view();
    expect(first.can_edit).toBe(true);
    expect(first.items[0]).toMatchObject({ cfop: '6949', entry_cfop: null, operation_id: null, generates_finance: true });

    await call('put', '/admin/fiscal/cfop-entry-map').send({ supplierCfop: '6949', entryCfop: '2102' }).expect(200);
    expect((await view()).items[0]).toMatchObject({ entry_cfop: '2102', operation_name: 'COMPRA DE MERCADORIA', manual: false });
    const map = ((await call('get', '/admin/fiscal/operations').expect(200)).body as Json).entry_map as Json[];
    expect(map).toContainEqual({ supplier_cfop: '6949', entry_cfop: '2102' });
    expect(codeOf(await call('put', '/admin/fiscal/cfop-entry-map').send({ supplierCfop: '1102', entryCfop: '2102' }).expect(422))).toBe('FA329');
    expect(codeOf(await call('put', '/admin/fiscal/cfop-entry-map', OPERATOR).send({ supplierCfop: '6949', entryCfop: '2102' }).expect(403))).toBe('FA002');

    // À mão: a transferência de entrada não gera financeiro, e a nota fica sem contas a pagar.
    const transfer = (first.options as Json[]).find((o) => o.name === 'TRANSFERENCIA DE MERCADORIA')!;
    const itemId = first.items[0].item_id as string;
    await call('put', `/admin/purchase-invoice-items/${itemId}/operation`).send({ operationId: transfer.id }).expect(200);
    expect((await view()).items[0]).toMatchObject({ operation_id: transfer.id, manual: true, generates_finance: false });
    expect((await call('get', `/admin/purchase-invoices/${id}/payable`).expect(200)).body).toMatchObject({
      invoice_total: 0, note_total: 20, excluded_total: 20, no_finance: true, suggestion: [] });
    await call('put', `/admin/purchase-invoice-items/${itemId}/operation`).send({ operationId: null }).expect(200);
    expect((await view()).items[0]).toMatchObject({ operation_name: 'COMPRA DE MERCADORIA', manual: false });
    expect((await call('get', `/admin/purchase-invoices/${id}/payable`).expect(200)).body).toMatchObject({ invoice_total: 20, no_finance: false });

    await call('put', `/admin/purchase-invoice-items/${itemId}/operation`).send({ operationId: 'x' }).expect(422);
    expect(codeOf(await call('put', `/admin/purchase-invoice-items/${itemId}/operation`).send({ operationId: randomUUID() }).expect(422))).toBe('FA328');
    await call('put', `/admin/purchase-invoice-items/${itemId}/operation`, OPERATOR).send({ operationId: null }).expect((r) => expect([403, 404]).toContain(r.status));
    await call('put', '/admin/fiscal/cfop-entry-map').send({ supplierCfop: '6949', entryCfop: null }).expect(200);
  });

  it('atualização de preços pela API e margem e custo no cadastro do produto', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `PRECO-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM DO PRECO' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    const productId = ((await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201)).body as Json)
      .productId as string | undefined;
    const linked = (((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[])[0].product_id as string;
    expect(productId ?? linked).toBe(linked);
    // Margem de 50% da rede no cadastro: custo 10 → R$ 20,00.
    expect(codeOf(await call('post', `/admin/products/${linked}/pricing`).send({ margin: '50' }).expect(422))).toBe('FA005');
    await call('post', `/admin/products/${linked}/pricing`).send({ margin: 50, reason: 'Margem padrão' }).expect(201);
    expect((await call('get', `/admin/products/${linked}/pricing`).expect(200)).body).toMatchObject({ network: { margin_percent: 50, reference_cost: null } });
    expect((await call('get', `/admin/purchase-invoices/${id}/prices`).expect(200)).body).toMatchObject({ posted: false, items: [] });
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);
    const screen = (await call('get', `/admin/purchase-invoices/${id}/prices`).expect(200)).body as Json;
    expect(screen).toMatchObject({ posted: true, can_apply: true, items: [{ product_id: linked, entry_cost: 10, margin_percent: 50, suggested_price: 20 }] });
    // A família de preço (a cópia entra na da origem) vem uma vez, fora das linhas, com o produto da linha junto.
    const familyKey = screen.items[0].family?.key as string | undefined;
    if (familyKey) {
      expect(screen.items[0].family).not.toHaveProperty('products');
      expect((screen.families[familyKey] as Json[]).map((member) => member.product_id)).toContain(linked);
    } else {
      expect(screen.families).toEqual({});
    }
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/prices`).send({ items: 'x' }).expect(422))).toBe('FA637');
    // Agenda para amanhã (data inválida recusa), cancela e aplica agora: só o enviado.
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/prices`).send({ items: [{ productId: linked, price: 21.5 }], scheduleFor: '31/12/2026' }).expect(422))).toBe('FA637');
    const tomorrow = new Date(Date.now() + 36 * 3600 * 1000).toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
    expect((await call('post', `/admin/purchase-invoices/${id}/prices`).send({ items: [{ productId: linked, price: 21.5, margin: 53.49 }], scheduleFor: tomorrow }).expect(200)).body).toEqual({ applied: 0, scheduled: 1 });
    const pending = (await call('get', '/admin/purchase-prices/pending').expect(200)).body as Json;
    expect((pending.items as Json[]).find((row) => row.product_id === linked)).toMatchObject({ invoice_id: id, decision: { status: 'scheduled', price: 21.5 } });
    await call('post', `/admin/purchase-invoices/${id}/prices/${linked}/cancel-schedule`).expect(200);
    expect((await call('post', `/admin/purchase-invoices/${id}/prices`).send({ items: [{ productId: linked, price: 21.5 }] }).expect(200)).body).toEqual({ applied: 1, scheduled: 0 });
    // Já decidido: não aplica nem descarta de novo.
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/prices`).send({ items: [{ productId: linked, price: 22 }] }).expect(422))).toBe('FA637');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/prices/discard`).send({ productIds: [linked] }).expect(422))).toBe('FA637');
    const pricing = (await call('get', `/admin/products/${linked}/pricing`).expect(200)).body as Json;
    expect((pricing.branches as Json[]).find((row) => row.branch_name === 'LOJA CENTRO')).toMatchObject({ own: false, reference_cost: 10 });
  });

  it('fracionamento na conferência pela API: grava no vínculo; valor inválido e sem permissão não', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `FRAC-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM FRACIONADO' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    const path = `/admin/purchase-invoice-items/${item.id}/checkin-fraction`;
    expect(codeOf(await call('post', path).send({ fraction: '10' }).expect(422))).toBe('FA668');
    expect(codeOf(await call('post', path).send({ fraction: 0 }).expect(422))).toBe('FA668');
    expect(codeOf(await call('post', path, OPERATOR).send({ fraction: 10 }).expect(403))).toBe('FA002');
    await call('post', path).send({ fraction: 10 }).expect(200);
    const view = (await call('get', `/admin/purchase-invoices/${id}/checkin`).expect(200)).body as Json;
    expect((view.items as Json[])[0]).toMatchObject({ fraction: 10, fraction_editable: true });
    expect(view.can_edit_fraction).toBe(true);
    // A cor da linha: só abaixo, confere ou passou — nunca a quantidade da nota.
    const compare = `/admin/purchase-invoice-items/${item.id}/checkin-compare`;
    expect(codeOf(await call('post', compare).send({ stockQuantity: '20' }).expect(422))).toBe('FA629');
    expect(codeOf(await call('post', compare).send({ stockQuantity: -1 }).expect(422))).toBe('FA629');
    expect((await call('post', compare).send({ stockQuantity: 19 }).expect(200)).body).toEqual({ status: 'under' });
    expect((await call('post', compare).send({ stockQuantity: 21 }).expect(200)).body).toEqual({ status: 'over' });
    expect((await call('post', compare).send({ stockQuantity: 20 }).expect(200)).body).toEqual({ status: 'match', batches: [] });
    expect((await call('post', `/admin/purchase-invoices/${id}/checkin`).send({ counts: [{ itemId: item.id, stockQuantity: 20 }] }).expect(200)).body)
      .toEqual({ status: 'done', attempt: 1, divergent: [] });
  });

  it('conferência cega pela API: itens sem a quantidade, divergência, aceite e lançamento pelo contado', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `CONF-${randomInt(1e9)}`, ean: testGtin(), quantity: '4.0000', value: '40.00', description: 'ITEM CONFERIDO' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    const blind = (await call('get', `/admin/purchase-invoices/${id}/checkin`).expect(200)).body as Json;
    expect(blind).toMatchObject({ status: null, blocker: null, can_count: true });
    expect(blind.items[0]).not.toHaveProperty('invoice_quantity');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/post`).expect(409))).toBe('FA631');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/checkin`).send({ counts: [{ itemId: item.id, stockQuantity: '3' }] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/checkin`).send({ counts: [] }).expect(422))).toBe('FA005');
    expect((await call('post', `/admin/purchase-invoices/${id}/checkin`).send({ counts: [{ itemId: item.id, stockQuantity: 3 }] }).expect(200)).body)
      .toEqual({ status: 'divergent', attempt: 1, divergent: [item.id] });
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/checkin/accept`, OPERATOR).send({ reason: 'x' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/checkin/accept`).send({}).expect(422))).toBe('FA632');
    await call('post', `/admin/purchase-invoices/${id}/checkin/accept`).send({ reason: 'Uma caixa faltou' }).expect(200);
    const accepted = (await call('get', `/admin/purchase-invoices/${id}/checkin`).expect(200)).body as Json;
    expect(accepted).toMatchObject({ status: 'accepted', shortages: [{ quantity: 1, value: 10, status: 'pending' }] });
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);
  });

  it('conferência pela quantidade da nota e em grupo pela API; os volumes do frete saem do XML', async () => {
    const emitterCnpj = testCnpj();
    const ean = testGtin();
    const note = (quantity: string, volumes = '') =>
      buildNfe({
        destCnpj: CENTRO_CNPJ, emitterCnpj,
        items: [{ code: 'GRUPO-1', ean, quantity, value: '20.00', description: 'ITEM DO GRUPO' }],
        beforeSign: (x) => x.replace('</total>', `</total><transp><modFrete>0</modFrete>${volumes}</transp>`),
      });
    const first = note('2.0000', '<vol><qVol>3</qVol><esp>CAIXA</esp></vol><vol><qVol>1</qVol></vol>');
    const firstId = ((await send(first.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${firstId}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    const second = note('3.0000');
    const secondId = ((await send(second.xml).expect(201)).body as Json).id as string;
    const third = note('1.0000');
    const thirdId = ((await send(third.xml).expect(201)).body as Json).id as string;

    // Volumes na leitura da chave (Suri Equipe) e no painel da entrada.
    const check = (accessKey: string) => call('post', '/staff-app/goods-receipts/check', MANAGER).send({ branchId: CENTRO, accessKey });
    expect((await check(first.key).expect(200)).body).toMatchObject({ hasXml: true, volumes: 4 });
    expect((await check(second.key).expect(200)).body).toMatchObject({ hasXml: true, volumes: null });
    const panel = (await call('get', `/admin/purchase-entry-panel?branch=${CENTRO}`).expect(200)).body as Json;
    expect((panel.rows as Json[]).find((row) => row.id === firstId)).toMatchObject({ volumes: 4 });

    // Grupo: validação do corpo, fornecedor diferente e a tela cega.
    const groups = '/admin/purchase-checkin-groups';
    const ids = [firstId, secondId];
    expect(codeOf(await call('post', `${groups}/view`).send({}).expect(409))).toBe('FA589');
    expect(codeOf(await call('post', `${groups}/view`).send({ invoiceIds: ['x'] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `${groups}/view`).send({ invoiceIds: [firstId] }).expect(409))).toBe('FA589');
    expect(codeOf(await call('post', `${groups}/view`, OPERATOR).send({ invoiceIds: ids }).expect(403))).toBe('FA002');
    const stranger = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: 'GRUPO-2', ean, quantity: '1.0000', value: '10.00', description: 'ITEM DE OUTRO' }] });
    const strangerId = ((await send(stranger.xml).expect(201)).body as Json).id as string;
    expect(codeOf(await call('post', `${groups}/view`).send({ invoiceIds: [firstId, strangerId] }).expect(409))).toBe('FA588');
    const loose = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj, items: [{ code: `SOLTO-${randomInt(1e9)}`, ean: testGtin(), quantity: '1.0000', value: '10.00', description: 'ITEM SEM LIGAR' }] });
    const looseId = ((await send(loose.xml).expect(201)).body as Json).id as string;
    expect(codeOf(await call('post', `${groups}/view`).send({ invoiceIds: [firstId, looseId] }).expect(409))).toBe('FA590');
    const screen = (await call('post', `${groups}/view`).send({ invoiceIds: ids }).expect(200)).body as Json;
    expect(screen).toMatchObject({ can_count: true, can_fill: true });
    expect(new Set((screen.invoices as Json[]).map((row) => row.id as string))).toEqual(new Set(ids));
    expect(screen.items).toHaveLength(1);
    const productId = (screen.items as Json[])[0].product_id as string;
    expect(JSON.stringify(screen)).not.toMatch(/invoice_quantity|invoice_stock/);

    // Comparação e contagem: 5 nas notas, 4 contados; a falta fica na nota de número maior.
    expect(codeOf(await call('post', `${groups}/compare`).send({ invoiceIds: ids, productId, stockQuantity: '5' }).expect(422))).toBe('FA629');
    expect((await call('post', `${groups}/compare`).send({ invoiceIds: ids, productId, stockQuantity: 5 }).expect(200)).body).toEqual({ status: 'match' });
    expect(codeOf(await call('post', `${groups}/submit`).send({ invoiceIds: ids, counts: [] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `${groups}/submit`, MANAGER).send({ invoiceIds: ids, counts: [{ productId, stockQuantity: 4 }] }).expect(403))).toBe('FA002');
    const counted = (await call('post', `${groups}/submit`).send({ invoiceIds: ids, counts: [{ productId, stockQuantity: 4 }] }).expect(200)).body as Json;
    const last = first.number > second.number ? firstId : secondId;
    expect(Object.fromEntries((counted.invoices as Json[]).map((row) => [row.id as string, row.status as string]))).toEqual(
      Object.fromEntries(ids.map((id) => [id, id === last ? 'divergent' : 'done'])),
    );
    expect((await call('get', `/admin/purchase-invoices/${last}/checkin`).expect(200)).body).toMatchObject({ status: 'divergent', grouped: true });

    // Pela quantidade da nota: o operador não pode; o gerente pode, na nota e no grupo.
    expect(codeOf(await call('post', `/admin/purchase-invoices/${thirdId}/checkin/by-invoice`, OPERATOR).expect(403))).toBe('FA002');
    const filled = (await call('post', `/admin/purchase-invoices/${thirdId}/checkin/by-invoice`, MANAGER).expect(200)).body as Json;
    expect(filled).toMatchObject({ group: null, invoices: [{ id: thirdId, status: 'done' }] });
    expect((await call('get', `/admin/purchase-invoices/${thirdId}/checkin`).expect(200)).body).toMatchObject({ status: 'done', by_invoice: true });
    expect(codeOf(await call('post', `/admin/purchase-invoices/${thirdId}/checkin/by-invoice`, MANAGER).expect(409))).toBe('FA630');
    expect(codeOf(await call('post', `${groups}/by-invoice`, MANAGER).send({ invoiceIds: [last, strangerId] }).expect(409))).toBe('FA588');

    // Sugestão: o operador não pode; o gerente recebe as quantidades da nota e finaliza o que revisou.
    const suggestion = '/admin/purchase-checkin-suggestion';
    const suggestedPath = '/admin/purchase-checkin-suggested';
    expect(codeOf(await call('post', suggestion, OPERATOR).send({ invoiceIds: [last] }).expect(403))).toBe('FA002');
    const lines = ((await call('post', suggestion, MANAGER).send({ invoiceIds: [last] }).expect(200)).body as Json).lines as Json[];
    expect(lines.length).toBeGreaterThan(0);
    const reviewed = lines.map((line) => ({ id: line.id, stockQuantity: line.stock_quantity }));
    expect(codeOf(await call('post', suggestedPath, MANAGER).send({ invoiceIds: [last], counts: [{ id: lines[0].id, stockQuantity: '1' }] }).expect(422))).toBe('FA005');
    expect((await call('post', suggestedPath, MANAGER).send({ invoiceIds: [last], counts: reviewed }).expect(200)).body).toMatchObject({ status: 'done' });
    expect((await call('get', `/admin/purchase-invoices/${last}/checkin`).expect(200)).body).toMatchObject({ status: 'done', by_invoice: true });
  });

  it('recusa XML alterado, corpo que não é XML e nota de filial de fora', async () => {
    const tampered = buildNfe({ destCnpj: CENTRO_CNPJ, afterSign: (xml) => xml.replace('<qCom>2.0000</qCom>', '<qCom>9.0000</qCom>') });
    expect(codeOf(await send(tampered.xml).expect(422))).toBe('FA930');
    expect(codeOf(await call('post', '/admin/purchase-invoices').send({ xml: 'x' }).expect(422))).toBe('FA930');
    expect(codeOf(await send('não é xml').expect(422))).toBe('FA930');
    expect(codeOf(await send(buildNfe({ destCnpj: testCnpj() }).xml).expect(422))).toBe('FA927');
  });

  it('arquivo acima de 5 MB responde FA933', async () => {
    const big = `<nfeProc>${'a'.repeat(5 * 1024 * 1024 + 10)}</nfeProc>`;
    expect(codeOf(await send(big).expect(413))).toBe('FA933');
  });

  it('liga à mão, duplica cadastro e descarta', async () => {
    const ean = testGtin();
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `L-${randomInt(1e9)}`, ean }, { code: `D-${randomInt(1e9)}`, ean: testGtin(), description: 'ITEM DUPLICADO' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const items = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    expect(await call('post', `/admin/purchase-invoice-items/${items[0].id}/link`).send({ productId: DIPIRONA }).expect(200).then((r) => r.body))
      .toEqual({ barcodeAdded: true, barcodeConflict: false });
    const duplicated = ((await call('post', `/admin/purchase-invoice-items/${items[1].id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201)).body as Json).id as string;
    const after = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    expect(after.map((row) => [row.product_id, row.match_source])).toEqual([[DIPIRONA, 'manual'], [duplicated, 'duplicate']]);
    expect(after[1].product_name).toBe('ITEM DUPLICADO');

    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/discard`).send({}).expect(422))).toBe('FA302');
    await call('post', `/admin/purchase-invoices/${id}/discard`).send({ reason: 'Teste' }).expect(200);
    expect(codeOf(await call('get', `/admin/purchase-invoices/${id}`).expect(404))).toBe('FA006');
    // Nota descartada some para a conferência, como se não existisse.
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${items[0].id}/link`).send({ productId: DIPIRONA }).expect(404))).toBe('FA006');
  });

  it('o Gerente importa a nota da loja dele, mas não a de outra; o operador não importa', async () => {
    await send(buildNfe({ destCnpj: CENTRO_CNPJ }).xml, MANAGER).expect(201);
    expect(codeOf(await send(buildNfe({ destCnpj: SUL_CNPJ }).xml, MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await send(buildNfe({ destCnpj: CENTRO_CNPJ }).xml, OPERATOR).expect(403))).toBe('FA002');
    expect((await call('get', '/admin/purchase-invoices', OPERATOR).expect(200)).body).toEqual([]);
  });

  it('lança, mostra o custo, recusa liberação sem senha certa e estorna', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '4.0000', value: '40.00', description: 'ITEM PARA LANCAR' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/post`).expect(422))).toBe('FA934');
    const productId = ((await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201)).body as Json).id as string;

    const before = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(before).toMatchObject({ can_post: true, can_override_cost: true, events: [] });
    expect(before.items[0].posting).toMatchObject({ cost_status: 'first_entry', unit_cost: '10.000000', stock_quantity: '4.000', batch_status: 'not_required' });

    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/release-cost`).send({ reason: 'x', password: 'errada' }).expect(422))).toBe('FA409');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/release-cost`).send({ reason: 'x' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/release-cost`).send({ reason: 'x', password: PASSWORD }).expect(409))).toBe('FA941');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/batches`).send({ batches: 'x' }).expect(422))).toBe('FA936');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/batches`).send({ batches: [{ number: 'L1' }] }).expect(422))).toBe('FA936');
    await call('post', `/admin/purchase-invoice-items/${item.id}/batches`).send({ batches: [] }).expect(200);

    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/post`, OPERATOR).expect(403))).toBe('FA002');
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);
    const after = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(after.status).toBe('posted');
    expect(after.items[0].posting).toMatchObject({ cost_status: 'posted', new_average_cost: '10.000000' });
    expect(after.events).toEqual([expect.objectContaining({ kind: 'posted', reason: null, user_name: expect.any(String) })]);
    const costs = (await call('get', `/admin/products/${productId}/average-costs`).expect(200)).body as Json[];
    expect(costs).toEqual([expect.objectContaining({ branch_name: 'LOJA CENTRO', average_cost: '10.000000', stock_quantity: '4.000' })]);
    expect((await call('get', `/admin/products/${productId}/average-costs`, OPERATOR).expect(200)).body).toEqual([]);

    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/discard`).send({ reason: 'x' }).expect(409))).toBe('FA940');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/reverse`).send({}).expect(422))).toBe('FA302');
    await call('post', `/admin/purchase-invoices/${id}/reverse`).send({ reason: 'Teste de estorno' }).expect(200);
    expect(((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).status).toBe('review');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/reverse`).send({ reason: 'de novo' }).expect(409))).toBe('FA939');
  });

  it('lote digitado na entrada vira pedido de carta de correção ao fornecedor: texto, PDF, pedida, lista e prazo', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '4.0000', value: '40.00', description: 'ITEM COM LOTE' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    expect((await call('get', `/admin/purchase-invoices/${id}/correction`).expect(200)).body).toMatchObject({ correction: null });
    await call('post', `/admin/purchase-invoice-items/${item.id}/batches`).send({ batches: [{ number: 'LT9', quantity: '4', expiresOn: '2029-03-31' }] }).expect(200);
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);

    const correction = ((await call('get', `/admin/purchase-invoices/${id}/correction`).expect(200)).body as Json).correction as Json;
    expect(correction).toMatchObject({
      status: 'open', can_manage: true,
      lines: [{ field: 'batch', invoice_value: 'sem lote', correct_value: 'lote LT9, validade 31/03/2029 (4)' }],
    });
    expect(correction.text).toContain('Solicitamos a emissão de carta de correção eletrônica (CC-e)');
    const pdf = await call('get', `/admin/purchase-invoices/${id}/correction/pdf`).buffer(true).parse((res, done) => {
      const chunks: Buffer[] = [];
      res.on('data', (chunk: Buffer) => chunks.push(chunk));
      res.on('end', () => done(null, Buffer.concat(chunks)));
    }).expect(200);
    expect(pdf.headers['content-type']).toContain('application/pdf');
    expect((pdf.body as Buffer).subarray(0, 5).toString()).toBe('%PDF-');

    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/correction/request`, OPERATOR).expect(404))).toBe('FA006');
    expect((await call('post', `/admin/purchase-invoices/${id}/correction/request`).expect(200)).body).toEqual({ status: 'requested' });
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/correction/request`).expect(409))).toBe('FA818');
    const list = (await call('get', '/admin/purchase-corrections').expect(200)).body as Json[];
    expect(list.find((row) => row.invoice_id === id)).toMatchObject({ status: 'requested', request_channel: 'manual', lines: 1 });
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/correction/dismiss`).send({ reason: 'ab' }).expect(422))).toBe('FA619');
    await call('post', `/admin/purchase-invoices/${id}/correction/dismiss`).send({ reason: 'Resolvido por telefone' }).expect(200);
    expect(((await call('get', '/admin/purchase-corrections?todas=1').expect(200)).body as Json[]).find((row) => row.invoice_id === id))
      .toMatchObject({ status: 'dismissed' });

    // Prazo da rede: lê e muda (o operador, não).
    expect((await call('get', '/admin/purchase-correction-setting').expect(200)).body).toMatchObject({ can_edit: true });
    expect(codeOf(await call('post', '/admin/purchase-correction-setting').send({ reminderDays: 'sete' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/purchase-correction-setting', OPERATOR).send({ reminderDays: 5 }).expect(403))).toBe('FA002');
    await call('post', '/admin/purchase-correction-setting').send({ reminderDays: 10 }).expect(200);
    expect((await call('get', '/admin/purchase-correction-setting').expect(200)).body).toMatchObject({ reminder_days: 10 });
    await call('post', '/admin/purchase-correction-setting').send({ reminderDays: 7 }).expect(200);
  });

  it('fornecedor com o pedido por e-mail: a rotina manda o texto com o PDF pela conta da filial e a pendência fica pedida por e-mail', async () => {
    const account = { user: 'centro@farmaerp.test', pass: 'senhadeappteste1' };
    const smtp = fakeSmtp(account);
    const port = await listen(smtp.server);
    process.env.MAIL_TEST_PLAIN = '1';
    const mailSettings = (sendCorrections: boolean) => ({
      address: account.user, smtpHost: '127.0.0.1', smtpPort: port, imapHost: '127.0.0.1', imapPort: 993, sendCorrections,
    });
    try {
      await call('post', `/admin/mail/accounts/${CENTRO}`).send(mailSettings(false)).expect(200);
      await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: account.pass }).expect(200);
      const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM POR EMAIL' }] });
      const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
      const detail = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
      const supplier = (await call('get', `/admin/suppliers/${detail.supplier_id}`).expect(200)).body as Json;
      await call('patch', `/admin/suppliers/${detail.supplier_id}`).send({
        legalName: supplier.legal_name, tradeName: supplier.trade_name, stateRegistration: supplier.state_registration, phone: supplier.phone,
        postalCode: supplier.postal_code, street: supplier.street, streetNumber: supplier.street_number, complement: supplier.complement,
        district: supplier.district, city: supplier.city, cityCode: supplier.city_code, state: supplier.state,
        email: 'compras@fornecedor.test', correctionByEmail: true,
      }).expect(200);
      expect((await call('get', `/admin/suppliers/${detail.supplier_id}`).expect(200)).body).toMatchObject({ correction_by_email: true });
      const [item] = detail.items as Json[];
      await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
      await call('post', `/admin/purchase-invoice-items/${item.id}/batches`).send({ batches: [{ number: 'EM1', quantity: '2', expiresOn: '2029-05-31' }] }).expect(200);
      await checkIn(id);
      await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);
      // Filial com o envio desligado: o pedido espera na fila e a rotina não pega.
      expect((await call('get', `/admin/purchase-invoices/${id}/correction`).expect(200)).body).toMatchObject({
        email_enabled: false, correction: { status: 'open', email: { to: 'compras@fornecedor.test', status: 'pending' } },
      });
      expect(await app.get(CorrectionMailService).tick()).toEqual({ sent: 0, failed: 0 });
      await call('post', `/admin/mail/accounts/${CENTRO}`).send(mailSettings(true)).expect(200);
      expect((await call('get', `/admin/purchase-invoices/${id}/correction`).expect(200)).body).toMatchObject({ email_enabled: true });

      // Senha errada: a conta para e o pedido não perde a tentativa.
      await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: 'senhaerradateste' }).expect(200);
      expect((await app.get(CorrectionMailService).tick()).sent).toBe(0);
      const paused = ((await call('get', '/admin/mail/accounts').expect(200)).body as Json[]).find((row) => row.branch_id === CENTRO) as Json;
      expect(paused.account).toMatchObject({ auth_failed_at: expect.any(String), inbox_last_code: 'FA625' });
      expect((await call('get', `/admin/purchase-invoices/${id}/correction`).expect(200)).body).toMatchObject({
        correction: { status: 'open', email: { status: 'pending', attempts: 0 } },
      });
      // Parada, a rodada seguinte nem entra no servidor.
      const logins = smtp.logins.length;
      expect(await app.get(CorrectionMailService).tick()).toEqual({ sent: 0, failed: 0 });
      expect(smtp.logins.length).toBe(logins);
      // Senha certa de novo: solta a conta e o pedido sai na hora.
      await call('post', `/admin/mail/accounts/${CENTRO}/password`).send({ password: account.pass }).expect(200);

      const result = await app.get(CorrectionMailService).tick();
      expect(result).toMatchObject({ failed: 0 });
      expect(result.sent).toBeGreaterThanOrEqual(1);
      // O assunto vai codificado (tem acento): procura pelo destinatário.
      const mail = smtp.messages.find((message) => message.to.includes('RCPT TO:<compras@fornecedor.test>'));
      expect(mail?.data).toMatch(/^Subject: .+/m);
      expect(mail?.to).toEqual(['RCPT TO:<compras@fornecedor.test>']);
      // Sai pela conta da filial, entrando com o usuário e a senha dela.
      expect(mail?.from).toBe(`MAIL FROM:<${account.user}>`);
      expect(smtp.logins).toContain(account.user);
      expect(mail?.data).toContain('Pedido-carta-de-correcao.pdf');
      expect((await call('get', `/admin/purchase-invoices/${id}/correction`).expect(200)).body).toMatchObject({
        correction: { status: 'requested', request_channel: 'email', email: { status: 'sent' } },
      });
    } finally {
      await call('post', `/admin/mail/accounts/${CENTRO}`).send(mailSettings(false)).expect(200);
      delete process.env.MAIL_TEST_PLAIN;
      await close(smtp.server);
    }
  });

  it('altera o fracionamento da nota lançada e cancela; o operador não faz nenhum dos dois', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM PARA CANCELAR' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);

    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/fraction`).send({ fraction: '5', reason: 'x' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/fraction`).send({ fraction: 5 }).expect(422))).toBe('FA302');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${item.id}/fraction`, OPERATOR).send({ fraction: 5, reason: 'x' }).expect(403))).toBe('FA002');
    await call('post', `/admin/purchase-invoice-items/${item.id}/fraction`).send({ fraction: 5, reason: 'Caixa com 5' }).expect(200);
    const changed = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(changed).toMatchObject({ can_cancel: true, can_negative_stock: true, cancel_reason: null, cancelled_by_name: null });
    expect(changed.items[0]).toMatchObject({ fraction: '5.000', stock_quantity: '10.000' });
    expect(changed.items[0].posting).toMatchObject({ fraction: '5.000', stock_quantity: '10.000', unit_cost: '2.000000' });
    expect(changed.audit[0]).toMatchObject({ kind: 'fraction_changed', detail: expect.objectContaining({ from: 1, to: 5 }) });

    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/cancel`, OPERATOR).send({ reason: 'x' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/cancel`).send({}).expect(422))).toBe('FA302');
    await call('post', `/admin/purchase-invoices/${id}/cancel`).send({ reason: 'Mercadoria não veio' }).expect(200);
    const cancelled = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(cancelled).toMatchObject({ status: 'cancelled', cancel_reason: 'MERCADORIA NÃO VEIO', cancelled_by_name: expect.any(String), cancelled_at: null });
    expect(cancelled.events.map((event: Json) => event.kind)).toEqual(['posted', 'cancelled']);
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/cancel`).send({ reason: 'de novo' }).expect(409))).toBe('FA764');
    expect(codeOf(await call('post', `/admin/purchase-invoices/${randomUUID()}/cancel`).send({ reason: 'x' }).expect(404))).toBe('FA006');
  });

  it('manutenção de notas: lista as lançadas e altera o fracionamento de vários itens de uma vez', async () => {
    const number = randomInt(1, 999_999_999);
    const nfe = buildNfe({
      destCnpj: CENTRO_CNPJ,
      number,
      items: [
        { code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM MANUTENCAO 1' },
        { code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '3.0000', value: '30.00', description: 'ITEM MANUTENCAO 2' },
      ],
    });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const items = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    for (const item of items) {
      await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    }
    const path = `/admin/purchase-invoices/${id}/fractions`;
    const both = { items: [{ itemId: items[0].id, fraction: 5 }, { itemId: items[1].id, fraction: 2 }], reason: 'Caixas conferidas' };
    // Ainda na conferência: não está lançada.
    expect(codeOf(await call('post', path).send(both).expect(409))).toBe('FA939');
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);

    const listed = (await call('get', `/admin/purchase-maintenance?branch=${CENTRO}&number=${number}`).expect(200)).body as Json[];
    expect(listed.map((row) => row.id)).toContain(id);
    expect(codeOf(await call('get', '/admin/purchase-maintenance?from=2026-13-01').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/purchase-maintenance?number=abc').expect(422))).toBe('FA005');

    expect(codeOf(await call('post', path).send({ items: [], reason: 'x' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path).send({ items: [{ itemId: items[0].id, fraction: '5' }], reason: 'x' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path).send({ items: both.items }).expect(422))).toBe('FA302');
    expect(codeOf(await call('post', path, OPERATOR).send(both).expect(403))).toBe('FA002');
    expect((await call('post', path).send(both).expect(200)).body).toEqual({ changed: 2 });
    const changed = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(changed.items.map((item: Json) => [item.fraction, item.stock_quantity])).toEqual([['5.000', '10.000'], ['2.000', '6.000']]);
    expect(codeOf(await call('post', path).send(both).expect(409))).toBe('FA765');
  });

  it('manutenção de notas: exclui a entrada, mantém o título com baixa e recupera quando a nota volta', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `X-${randomInt(1e9)}`, ean: testGtin(), quantity: '2.0000', value: '20.00', description: 'ITEM EXCLUSAO' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    const path = `/admin/purchase-invoices/${id}/delete`;
    // Ainda na conferência: não está lançada.
    expect(codeOf(await call('post', path).send({ reason: 'Filial errada' }).expect(409))).toBe('FA939');
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`)
      .send({ titles: [{ number: 'E1', dueDate: '2026-12-01', amount: 12 }, { number: 'E2', dueDate: '2027-01-10', amount: 8 }] }).expect(200);
    const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
    const rows = (((await call('get', '/admin/payables?status=all').expect(200)).body as Json).rows as Json[]).filter((r) => r.invoice_id === id);
    const paid = rows.find((r) => r.number === 'E1') as Json;
    await call('post', `/admin/payables/${paid.id}/payments`).send({ paidOn: today, principal: 12, method: 'pix' }).expect(201);

    expect((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body).toMatchObject({ can_delete: true });
    expect((await call('get', `/admin/purchase-invoices/${id}`, MANAGER).expect(200)).body).toMatchObject({ can_delete: false });
    const preview = (await call('get', `/admin/purchase-invoices/${id}/delete-preview`).expect(200)).body as Json;
    expect(preview).toMatchObject({ can_delete: true, has_return: false, open_titles: 1, open_total: 8, kept_titles: [{ number: 'E1', paid: 12, status: 'paid' }] });
    expect(codeOf(await call('get', '/admin/purchase-invoices/x/delete-preview').expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path).send({}).expect(422))).toBe('FA302');
    expect(codeOf(await call('post', path, MANAGER).send({ reason: 'Filial errada' }).expect(403))).toBe('FA002');
    expect((await call('post', path).send({ reason: 'Filial errada' }).expect(200)).body).toEqual({ removed_titles: 1, kept_titles: 1 });
    expect(codeOf(await call('get', `/admin/purchase-invoices/${id}`).expect(404))).toBe('FA006');
    expect(codeOf(await call('post', path).send({ reason: 'De novo' }).expect(404))).toBe('FA006');

    // O mesmo XML entra de novo: o título pago volta e a sugestão é só o restante.
    const again = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const payable = (await call('get', `/admin/purchase-invoices/${again}/payable`).expect(200)).body as Json;
    expect(payable).toMatchObject({ recovered_total: 12, recovered: [{ number: 'E1', paid: 12, status: 'paid' }] });
    const [again1] = ((await call('get', `/admin/purchase-invoices/${again}`).expect(200)).body as Json).items as Json[];
    if (again1.product_id === null) {
      await call('post', `/admin/purchase-invoice-items/${again1.id}/link`).send({ productId: item.product_id ?? DIPIRONA }).expect(201);
    }
    await checkIn(again);
    await call('post', `/admin/purchase-invoices/${again}/payable`).send({ titles: [{ number: 'E2', dueDate: '2027-01-10', amount: 8 }] }).expect(200);
    const confirmed = ((await call('get', `/admin/purchase-invoices/${again}/payable`).expect(200)).body as Json).confirmed as Json;
    expect(confirmed).toMatchObject({ payable_total: 20, difference: 0 });
    expect((confirmed.titles as Json[]).map((t) => [t.line, t.number, t.status, t.recovered])).toEqual([[1, 'E1', 'paid', true], [2, 'E2', 'open', false]]);
  });

  it('devolve ao fornecedor como espelho da nota; depois a nota não se estorna', async () => {
    const nfe = buildNfe({ destCnpj: CENTRO_CNPJ, items: [{ code: `P-${randomInt(1e9)}`, ean: testGtin(), quantity: '4.0000', value: '40.00', description: 'ITEM PARA DEVOLVER' }] });
    const id = ((await send(nfe.xml).expect(201)).body as Json).id as string;
    const [item] = ((await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json).items as Json[];
    await call('post', `/admin/purchase-invoice-items/${item.id}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
    await checkIn(id);
    await call('post', `/admin/purchase-invoices/${id}/payable`).send({}).expect(200);

    const before = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(before.returns).toMatchObject({ can_return: true, returns: [] });
    expect(before.returns.items[0]).toMatchObject({ item_id: item.id, entered: 4, returned: 0, available: 4 });

    const path = `/admin/purchase-invoices/${id}/returns`;
    expect(codeOf(await call('post', path).send({ items: 'x', reason: 'Avaria' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path).send({ items: [{ itemId: item.id, quantity: '1' }], reason: 'Avaria' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path, OPERATOR).send({ items: [{ itemId: item.id, quantity: 1 }], reason: 'Avaria' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', path).send({ items: [{ itemId: item.id, quantity: 9 }], reason: 'Avaria' }).expect(409))).toBe('FA768');
    const created = (await call('post', path).send({ items: [{ itemId: item.id, quantity: 1 }], reason: 'Avaria na entrega' }).expect(201)).body as Json;
    expect(created.id).toEqual(expect.any(String));

    const after = (await call('get', `/admin/purchase-invoices/${id}`).expect(200)).body as Json;
    expect(after.returns.items[0]).toMatchObject({ returned: 1, available: 3 });
    expect(after.returns.returns[0]).toMatchObject({ number: 1, reason: 'AVARIA NA ENTREGA', total_value: 10, user_name: expect.any(String) });
    expect(after.audit[0]).toMatchObject({ kind: 'returned' });
    expect(codeOf(await call('post', `/admin/purchase-invoices/${id}/reverse`).send({ reason: 'Errada' }).expect(409))).toBe('FA767');
  });

  it('identificadores e filtros inválidos', async () => {
    await call('get', '/admin/purchase-invoices?status=x').expect(422);
    await call('get', '/admin/purchase-invoices?status=posted').expect(200);
    await call('get', '/admin/purchase-invoices?branch=x').expect(422);
    expect(codeOf(await call('get', `/admin/purchase-invoices/${randomUUID()}`).expect(404))).toBe('FA006');
    expect(codeOf(await call('post', `/admin/purchase-invoice-items/${randomUUID()}/link`).send({ productId: DIPIRONA }).expect(404))).toBe('FA006');
  });
});
