// Fornecedores e códigos de fornecedor contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt, randomUUID } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
type Method = 'get' | 'post' | 'patch';

/** CNPJ válido e aleatório, com raiz que não é de empresa real conhecida. */
function cnpj(): string {
  const base = `${randomInt(10_000_000, 100_000_000)}0001`;
  const digit = (text: string) => {
    const weights = text.length === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    const rest = text.split('').reduce((sum, c, i) => sum + Number(c) * weights[i], 0) % 11;
    return rest < 2 ? 0 : 11 - rest;
  };
  const first = digit(base);
  return `${base}${first}${digit(`${base}${first}`)}`;
}

describe('fornecedores contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: Method, path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const create = async (body: Json = {}, email = ADMIN) =>
    ((await call('post', '/admin/suppliers', email).send({ cnpj: cnpj(), legalName: 'Distribuidora Integração Ltda', ...body }).expect(201)).body as Json).id as string;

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

  it('sem sessão, responde 401', async () => {
    const server = app.getHttpServer();
    await request(server).get('/admin/suppliers').set('X-Forwarded-For', newIp()).expect(401);
    await request(server).get(`/admin/products/${DIPIRONA}/suppliers`).set('X-Forwarded-For', newIp()).expect(401);
  });

  it('cadastra com pontuação, mostra o detalhe e acha na busca', async () => {
    const raw = cnpj();
    const masked = `${raw.slice(0, 2)}.${raw.slice(2, 5)}.${raw.slice(5, 8)}/${raw.slice(8, 12)}-${raw.slice(12)}`;
    const id = await create({ cnpj: masked, legalName: 'Medicamentos Integração Ltda', state: 'SP', stateRegistration: '110.042.490.114' });
    const detail = (await call('get', `/admin/suppliers/${id}`).expect(200)).body as Json;
    expect(detail).toMatchObject({ cnpj: raw, legal_name: 'MEDICAMENTOS INTEGRAÇÃO LTDA', state: 'SP', state_registration: '110042490114', products: [] });
    const found = (await call('get', `/admin/suppliers?q=${raw.slice(0, 8)}`).expect(200)).body as Json[];
    expect(found.map((row) => row.id)).toContain(id);
  });

  it('cadastra fornecedor com CPF e recusa o CPF inválido', async () => {
    // CPF de teste, gerado: nove números ao acaso e os dois dígitos.
    const base = Array.from({ length: 9 }, (_, i) => (i === 0 ? 1 : randomInt(10)));
    if (new Set(base).size === 1) base[1] = 2;
    const digit = (digits: number[]) => ((digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11) % 10;
    const first = digit(base);
    const raw = [...base, first, digit([...base, first])].join('');
    const id = await create({ cnpj: `${raw.slice(0, 3)}.${raw.slice(3, 6)}.${raw.slice(6, 9)}-${raw.slice(9)}`, legalName: 'Maria do Imóvel' });
    expect((await call('get', `/admin/suppliers/${id}`).expect(200)).body).toMatchObject({ cnpj: raw, legal_name: 'MARIA DO IMÓVEL' });
    expect(codeOf(await call('post', '/admin/suppliers').send({ cnpj: '11144477734', legalName: 'X' }).expect(422))).toBe('FA902');
  });

  it('recusa CNPJ repetido, inválido e dados errados com o código certo', async () => {
    const shared = cnpj();
    await create({ cnpj: shared });
    expect(codeOf(await call('post', '/admin/suppliers').send({ cnpj: shared, legalName: 'Outra' }).expect(409))).toBe('FA923');
    expect(codeOf(await call('post', '/admin/suppliers').send({ cnpj: '11111111111111', legalName: 'X' }).expect(422))).toBe('FA902');
    expect(codeOf(await call('post', '/admin/suppliers').send({ cnpj: cnpj(), legalName: 'X', stateRegistration: '110042490114' }).expect(422))).toBe('FA924');
    expect(codeOf(await call('post', '/admin/suppliers').send({ cnpj: cnpj(), legalName: 1 }).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/suppliers?limit=abc').expect(422))).toBe('FA005');
  });

  it('financeiro: grava o combinado da rede e a exceção da filial, com histórico e recusas', async () => {
    const BRANCH = '019a0000-0000-7000-8000-000000000005';
    const id = await create();
    const path = `/admin/suppliers/${id}/finance`;
    const put = (body: Json, email = ADMIN) =>
      request(app.getHttpServer()).put(path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`).send(body);
    const options = [{ method: 'boleto', days: [28, 35], discountPercent: 2, main: true }];
    await put({ bankFee: 3.5, options }).expect(200);
    await put({ branch: BRANCH, bankFee: null, options: [] }).expect(200);
    const view = (await call('get', path).expect(200)).body as Json;
    expect(view).toMatchObject({ network: { bank_fee: 3.5, options: [{ days: [28, 35], discount_percent: 2 }] }, exceptions: [{ branch_id: BRANCH, bank_fee: null }] });
    await call('post', `${path}/${BRANCH}/remove`).expect(200);
    expect(((await call('get', path).expect(200)).body as Json).history).toHaveLength(3);
    expect(codeOf(await put({ options: 'x' }).expect(422))).toBe('FA418');
    expect(codeOf(await put({ options: [{ method: 'boleto', days: [35, 28], main: true }] }).expect(422))).toBe('FA418');
    expect(codeOf(await put({ branch: 'x', options }).expect(422))).toBe('FA005');
    expect(codeOf(await put({ options }, OPERATOR).expect(403))).toBe('FA002');
    await call('get', '/admin/payables?terms=off').expect(200);
    expect(codeOf(await call('get', '/admin/payables?terms=x').expect(422))).toBe('FA005');
  });

  it('sugestão de compra: lista da filial, filtros e recusas', async () => {
    const BRANCH = '019a0000-0000-7000-8000-000000000005';
    const path = `/admin/purchase-suggestion?branch=${BRANCH}`;
    const result = (await call('get', path).expect(200)).body as Json;
    expect(result).toMatchObject({ total: expect.any(Number), withoutSupplier: expect.any(Number), estimatedTotal: expect.any(Number), listed: expect.any(Number) });
    expect(Array.isArray(result.products)).toBe(true);
    expect(Array.isArray(result.suppliers)).toBe(true);
    expect(Array.isArray(result.noted)).toBe(true);
    for (const row of result.products as Json[]) {
      // Produto com encomenda de cliente entra mesmo acima do mínimo.
      if ((row.requested as number) === 0) expect((row.stock as number) + (row.incoming as number)).toBeLessThanOrEqual(row.minimum as number);
      expect(row.suggested as number).toBeGreaterThanOrEqual(row.needed as number);
    }
    const none = (await call('get', `${path}&supplier=none&q=`).expect(200)).body as Json;
    expect((none.products as Json[]).every((row) => row.supplierId === null)).toBe(true);
    const other = (await call('get', `${path}&supplier=${randomUUID()}`).expect(200)).body as Json;
    expect(other.products).toEqual([]);
    expect(codeOf(await call('get', '/admin/purchase-suggestion').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `${path}&supplier=nada`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `${path}&q=${'x'.repeat(101)}`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', path, OPERATOR).expect(403))).toBe('FA002');
    await call('get', path, MANAGER).expect(200);
  });

  it('sugestão com filtros: opções, lista por filial e pedidos do fornecedor de uma vez', async () => {
    const BRANCH = '019a0000-0000-7000-8000-000000000005';
    const options = (await call('get', '/admin/purchase-suggestion/options').expect(200)).body as Json;
    const branches = options.branches as Json[];
    expect(branches.find((row) => row.id === BRANCH)).toMatchObject({ canOrder: true, canSeeSales: true });
    for (const field of ['categories', 'manufacturers', 'commissionGroups', 'pricingGroups', 'priceFamilies', 'purchaseGroups', 'suppliers', 'combos']) {
      expect(Array.isArray(options[field])).toBe(true);
    }
    const list = (body: Json, email = ADMIN) => call('post', '/admin/purchase-suggestion/list', email).send(body);
    const all = (await list({ branches: branches.map((row) => row.id), basis: 'all' }).expect(200)).body as Json;
    expect((all.lines as Json[]).some((row) => row.productId === DIPIRONA && row.branchId === BRANCH)).toBe(true);
    for (const basis of ['minimum', 'maximum', 'sales']) await list({ branches: [BRANCH], basis }).expect(200);
    await list({ branches: [BRANCH], basis: 'sales', from: '2026-11-01', to: '2026-11-30' }).expect(200);
    const curves = (await list({ branches: [BRANCH], basis: 'all', curves: ['A', 'none'], ignoreNegative: true }).expect(200)).body as Json;
    expect(curves.ignoreNegative).toBe(true);
    // "Selecionar todos" numa caixa grande passa do limite padrão do corpo.
    const many = Array.from({ length: 4000 }, () => randomUUID());
    const big = (await call('post', '/admin/purchase-suggestion/list').set('Content-Type', 'application/vnd.suri.purchase-suggestion+json')
      .send(JSON.stringify({ branches: [BRANCH], basis: 'all', categories: many })).expect(200)).body as Json;
    expect(big.lines).toEqual([]);
    for (const bad of [{}, { branches: [] }, { branches: ['x'] }, { branches: [BRANCH], basis: 'outra' }, { branches: [BRANCH], suppliers: ['none'] },
      { branches: [BRANCH], curves: ['E'] }, { branches: [BRANCH], ignoreNegative: 'sim' },
      { branches: [BRANCH], from: '2026-11-01' }, { branches: [BRANCH], from: '2026-11-30', to: '2026-11-01' }, { branches: [BRANCH], from: '2026-02-31', to: '2026-03-01' }]) {
      expect(codeOf(await list(bad).expect(422))).toBe('FA005');
    }
    expect(codeOf(await list({ branches: [BRANCH] }, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/purchase-suggestion/options', OPERATOR).expect(403))).toBe('FA002');

    const supplierId = await create();
    const batch = (orders: Json[], email = ADMIN) => call('post', '/admin/purchase-orders/batch', email).send({ supplierId, orders });
    const items = [{ productId: DIPIRONA, quantity: 6 }];
    const saved = (await batch([{ branchId: BRANCH, items }]).expect(201)).body as Json;
    expect(saved.orders).toEqual([{ branchId: BRANCH, id: expect.any(String) }]);
    // Uma filial recusada: nada fica gravado, e a resposta diz qual.
    const before = ((await call('get', `/admin/purchase-orders?branch=${BRANCH}&supplier=${supplierId}`).expect(200)).body as Json).orders as Json[];
    const refused = await batch([{ branchId: BRANCH, items: [{ productId: randomUUID(), quantity: 1 }] }]).expect(422);
    expect(refused.body).toMatchObject({ code: 'FA970', detail: expect.stringContaining('Nenhum pedido foi gravado') });
    const after = ((await call('get', `/admin/purchase-orders?branch=${BRANCH}&supplier=${supplierId}`).expect(200)).body as Json).orders as Json[];
    expect(after).toHaveLength(before.length);
    expect(codeOf(await batch([]).expect(422))).toBe('FA005');
    expect(codeOf(await batch([{ branchId: BRANCH, items: [] }]).expect(422))).toBe('FA005');
    expect(codeOf(await batch([{ branchId: BRANCH, items }, { branchId: BRANCH, items }]).expect(422))).toBe('FA005');
    expect(codeOf(await batch([{ branchId: BRANCH, items }], OPERATOR).expect(403))).toBe('FA002');
  });

  it('pedido de compra: grava, altera, envia, encerra e recusa o que não pode', async () => {
    const BRANCH = '019a0000-0000-7000-8000-000000000005';
    const supplierId = await create();
    const id = ((await call('post', '/admin/purchase-orders').send({ branchId: BRANCH, supplierId, items: [{ productId: DIPIRONA, quantity: 12 }] }).expect(201)).body as Json).id as string;
    let order = (await call('get', `/admin/purchase-orders/${id}`).expect(200)).body as Json;
    expect(order).toMatchObject({ status: 'draft', supplierId, canManage: true, number: expect.any(Number) });
    expect(order.items).toEqual([expect.objectContaining({ productId: DIPIRONA, quantity: 12, received: 0, pending: 12 })]);

    await call('put', `/admin/purchase-orders/${id}`).send({ items: [{ productId: DIPIRONA, quantity: 24 }] }).expect(200);
    await call('post', `/admin/purchase-orders/${id}/send`).expect(201);
    order = (await call('get', `/admin/purchase-orders/${id}`).expect(200)).body as Json;
    expect(order).toMatchObject({ status: 'sent' });
    expect((order.items as Json[])[0].quantity).toBe(24);
    expect(codeOf(await call('put', `/admin/purchase-orders/${id}`).send({ items: [] }).expect(409))).toBe('FA257');

    const open = (await call('get', `/admin/purchase-orders?branch=${BRANCH}&status=open&supplier=${supplierId}`).expect(200)).body as Json;
    expect(open.orders).toEqual([expect.objectContaining({ id, status: 'sent', products: 1, pending: 1 })]);
    await call('post', `/admin/purchase-orders/${id}/close`).expect(201);
    expect(((await call('get', `/admin/purchase-orders?branch=${BRANCH}&status=open&supplier=${supplierId}`).expect(200)).body as Json).orders).toEqual([]);
    expect(codeOf(await call('post', `/admin/purchase-orders/${id}/cancel`).expect(409))).toBe('FA257');

    expect(codeOf(await call('post', '/admin/purchase-orders').send({ branchId: BRANCH, supplierId, items: [{ productId: DIPIRONA, quantity: '3' }] }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/purchase-orders').send({ branchId: BRANCH, supplierId, items: [{ productId: DIPIRONA, quantity: 0 }] }).expect(422))).toBe('FA256');
    expect(codeOf(await call('post', '/admin/purchase-orders').send({ branchId: BRANCH, supplierId: randomUUID() }).expect(422))).toBe('FA256');
    expect(codeOf(await call('post', `/admin/purchase-orders/${id}/explode`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/purchase-orders?branch=${BRANCH}&status=nada`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/purchase-orders').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/purchase-orders/${randomUUID()}`).expect(404))).toBe('FA006');
    expect(codeOf(await call('post', '/admin/purchase-orders', OPERATOR).send({ branchId: BRANCH, supplierId }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', `/admin/purchase-orders?branch=${BRANCH}`, OPERATOR).expect(403))).toBe('FA002');
    await call('post', '/admin/purchase-orders', MANAGER).send({ branchId: BRANCH, supplierId }).expect(201);
  });

  it('anotação de compra e encomenda: lança, lista, entra na sugestão, entrega e dispensa', async () => {
    const BRANCH = '019a0000-0000-7000-8000-000000000005';
    const customers = (await call('get', '/admin/customers?q=').expect(200)).body as Json[];
    const note = ((await call('post', '/admin/purchase-requests').send({ branchId: BRANCH, kind: 'note', productId: DIPIRONA, note: 'Acabou no balcão' }).expect(201)).body as Json).id as string;
    let list = (await call('get', `/admin/purchase-requests?branch=${BRANCH}&kind=note&status=open`).expect(200)).body as Json;
    expect(list).toMatchObject({ canRequest: true, canManage: true });
    expect((list.requests as Json[]).find((row) => row.id === note)).toMatchObject({ kind: 'note', status: 'open', productId: DIPIRONA, note: 'ACABOU NO BALCÃO' });
    const suggestion = (await call('get', `/admin/purchase-suggestion?branch=${BRANCH}`).expect(200)).body as Json;
    const flagged = [...(suggestion.products as Json[]), ...(suggestion.noted as Json[])].find((row) => row.id === DIPIRONA) as Json;
    expect(flagged.notes).toBeGreaterThanOrEqual(1);
    expect(codeOf(await call('post', `/admin/purchase-requests/${note}/deliver`).expect(409))).toBe('FA259');
    expect(codeOf(await call('post', `/admin/purchase-requests/${note}/dismiss`).send({}).expect(422))).toBe('FA302');
    await call('post', `/admin/purchase-requests/${note}/dismiss`).send({ reason: 'Teste' }).expect(201);

    if (customers.length > 0) {
      const order = ((await call('post', '/admin/purchase-requests').send({ branchId: BRANCH, kind: 'customer_order', productId: DIPIRONA, customerId: customers[0].id, quantity: 2 }).expect(201)).body as Json).id as string;
      list = (await call('get', `/admin/purchase-requests?branch=${BRANCH}&status=pending`).expect(200)).body as Json;
      expect((list.requests as Json[]).find((row) => row.id === order)).toMatchObject({ kind: 'customer_order', quantity: 2, canDeliver: true });
      await call('post', `/admin/purchase-requests/${order}/deliver`).expect(201);
    }
    expect(codeOf(await call('post', '/admin/purchase-requests').send({ branchId: BRANCH, kind: 'customer_order', productId: DIPIRONA }).expect(422))).toBe('FA258');
    expect(codeOf(await call('post', '/admin/purchase-requests').send({ branchId: BRANCH, kind: 'outro', productId: DIPIRONA }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/purchase-requests').send({ branchId: BRANCH, kind: 'note', productId: DIPIRONA, note: 'x'.repeat(301) }).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/purchase-requests?branch=${BRANCH}&status=nada`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/purchase-requests').expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/admin/purchase-requests/${randomUUID()}/deliver`).expect(404))).toBe('FA006');
    // Quem lança encomenda busca o cliente sem ver o cadastro de clientes.
    if (customers.length > 0) {
      const name = String(customers[0].name).slice(0, 5);
      const found = (await call('get', `/admin/purchase-requests/customers?branch=${BRANCH}&q=${encodeURIComponent(name)}`, OPERATOR).expect(200)).body as Json[];
      expect(found.map((row) => row.id)).toContain(customers[0].id);
      expect(Object.keys(found[0]).sort()).toEqual(['document_masked', 'id', 'name']);
    }
    expect(codeOf(await call('get', `/admin/purchase-requests/customers?branch=${BRANCH}&q=ab`, OPERATOR).expect(422))).toBe('FA258');
    expect(codeOf(await call('get', `/admin/purchase-requests/customers?branch=${BRANCH}`, OPERATOR).expect(422))).toBe('FA005');
    // O operador de caixa também anota.
    await call('post', '/admin/purchase-requests', OPERATOR).send({ branchId: BRANCH, kind: 'note', productId: DIPIRONA }).expect(201);
  });

  it('liga o código ao produto, mostra nos dois lados e recusa código repetido', async () => {
    const id = await create();
    const code = `INT-${randomInt(1e9)}`;
    const relation = ((await call('post', `/admin/products/${DIPIRONA}/suppliers`).send({ supplierId: id, supplierCode: code, fractionQuantity: 20 }).expect(201)).body as Json).id as string;
    const onProduct = ((await call('get', `/admin/products/${DIPIRONA}/suppliers`).expect(200)).body as Json[]).find((row) => row.id === relation) as Json;
    expect(onProduct).toMatchObject({ supplier_id: id, supplier_code: code });
    expect(Number(onProduct.effective_fraction)).toBe(20);
    const onSupplier = ((await call('get', `/admin/suppliers/${id}`).expect(200)).body as Json).products as Json[];
    expect(onSupplier).toEqual([expect.objectContaining({ id: relation, product_id: DIPIRONA, product_name: expect.stringContaining('DIPIRONA') })]);
    expect(codeOf(await call('post', `/admin/products/${DIPIRONA}/suppliers`).send({ supplierId: id, supplierCode: code }).expect(409))).toBe('FA925');

    await call('patch', `/admin/product-suppliers/${relation}`).send({ fractionQuantity: null }).expect(200);
    const reset = ((await call('get', `/admin/products/${DIPIRONA}/suppliers`).expect(200)).body as Json[]).find((row) => row.id === relation) as Json;
    expect(reset.fraction_quantity).toBeNull();
    expect(Number(reset.effective_fraction)).toBe(1);

    await call('post', `/admin/product-suppliers/${relation}/remove`).expect(201);
    const after = (await call('get', `/admin/products/${DIPIRONA}/suppliers`).expect(200)).body as Json[];
    expect(after.map((row) => row.id)).not.toContain(relation);
  });

  it('encerrar o fornecedor tira ele da lista e encerra os códigos', async () => {
    const id = await create();
    await call('post', `/admin/products/${DIPIRONA}/suppliers`).send({ supplierId: id, supplierCode: `END-${randomInt(1e9)}` }).expect(201);
    await call('post', `/admin/suppliers/${id}/delete`).expect(201);
    expect(codeOf(await call('get', `/admin/suppliers/${id}`).expect(404))).toBe('FA006');
    const onProduct = (await call('get', `/admin/products/${DIPIRONA}/suppliers`).expect(200)).body as Json[];
    expect(onProduct.map((row) => row.supplier_id)).not.toContain(id);
  });

  it('o Gerente cadastra e liga código; o operador não vê nem altera', async () => {
    const id = await create({}, MANAGER);
    await call('post', `/admin/products/${DIPIRONA}/suppliers`, MANAGER).send({ supplierId: id, supplierCode: `GER-${randomInt(1e9)}` }).expect(201);
    expect(codeOf(await call('post', '/admin/suppliers', OPERATOR).send({ cnpj: cnpj(), legalName: 'X' }).expect(403))).toBe('FA002');
    expect((await call('get', '/admin/suppliers', OPERATOR).expect(200)).body).toEqual([]);
    expect(codeOf(await call('get', `/admin/suppliers/${id}`, OPERATOR).expect(404))).toBe('FA006');
  });

  it('identificadores inválidos e inexistentes', async () => {
    await call('get', '/admin/suppliers/nao-e-id').expect(422);
    expect(codeOf(await call('get', `/admin/suppliers/${randomUUID()}`).expect(404))).toBe('FA006');
    expect(codeOf(await call('post', `/admin/products/${DIPIRONA}/suppliers`).send({ supplierId: 'x', supplierCode: 'A' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `/admin/products/${DIPIRONA}/suppliers`).send({ supplierId: randomUUID(), supplierCode: 'A' }).expect(422))).toBe('FA004');
  });
});
