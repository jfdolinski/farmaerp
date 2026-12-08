import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Compras: anotação de compra e encomenda de cliente, na sugestão, no pedido e na chegada da nota.

let a;
let b;
let manager;
const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
/** Como a API, com o usuário informado, gravando de verdade. */
async function run(user, work) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    const result = await work(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const XML = () => `<nfeProc>${tag()}</nfeProc>`;
/** Nota de compra de um item, emitida `daysAgo` dias atrás. Devolve o id da nota. */
async function invoice(client, emitter, product, { quantity, unitPrice, daysAgo = 2, supplierCode }) {
  const number = randomInt(1, 999_999_999);
  const issued = new Date(Date.now() - daysAgo * 86400000).toISOString();
  const value = (quantity * unitPrice).toFixed(2);
  const xml = XML();
  const data = {
    accessKey: accessKey(emitter.cnpj, number), series: 1, number, issuedAt: issued, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: issued, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitter.cnpj, legalName: emitter.name, state: 'SP' },
    totals: { products: value, invoice: value },
    items: [{
      number: 1, supplierCode, barcode: product.code, description: 'ITEM DE TESTE', ncm: '30049099', cfop: '6102', unit: 'CX',
      quantity: quantity.toFixed(4), unitPrice: String(unitPrice), productsValue: value, batches: [],
    }],
  };
  return (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), xml, createHash('sha256').update(xml).digest('hex'),
  ])).rows[0].id;
}
async function product(name) {
  const code = gtin();
  const id = await run(a.admin, async (client) =>
    (await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode: code })])).rows[0].id);
  return { id, code };
}
const level = (prod, minimum, maximum) => ownerPool.query(
  'INSERT INTO product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum) VALUES ($1, $2, $3, $4, $5)',
  [a.group.id, a.branch1.id, prod.id, minimum, maximum]);
const suggested = async (prod) => run(a.admin, async (client) =>
  (await client.query('SELECT app.purchase_suggestion($1) AS r', [a.branch1.id])).rows[0].r.products.find((item) => item.id === prod.id));
const create = (user, items, { branch = a.branch1.id, supplier = supplierOneId } = {}) => run(user, async (client) =>
  (await client.query('SELECT app.create_purchase_order($1, $2, $3::jsonb) AS id', [branch, supplier, JSON.stringify(items)])).rows[0].id);
const update = (user, id, items) => run(user, (client) => client.query('SELECT app.update_purchase_order($1, $2::jsonb)', [id, JSON.stringify(items)]));
const act = (user, id, action) => run(user, (client) => client.query('SELECT app.purchase_order_action($1, $2)', [id, action]));
const detail = (user, id) => run(user, async (client) => (await client.query('SELECT app.purchase_order_detail($1) AS r', [id])).rows[0].r);
const list = (user, { branch = a.branch1.id, status = null, supplier = null } = {}) => run(user, async (client) =>
  (await client.query('SELECT app.purchase_orders($1, $2, $3) AS r', [branch, status, supplier])).rows[0].r);
const item = (order, prod) => order.items.find((entry) => entry.productId === prod.id);
/** Pedido já enviado. */
async function sent(items, options) {
  const id = await create(a.admin, items, options);
  await act(a.admin, id, 'send');
  return id;
}
/** Nota do fornecedor lançada; devolve o id. */
const posted = (emitter, prod, quantity) => run(a.admin, async (client) => {
  const id = await invoice(client, emitter, prod, { quantity, unitPrice: 4, supplierCode: `C-${prod.code}` });
  await postInvoice(client, id);
  return id;
});

function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const total = digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0);
    const rest = (total * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}

const ask = (user, kind, prod, { quantity = null, customer = null, note = null, branch = a.branch1.id } = {}) => run(user, async (client) =>
  (await client.query('SELECT app.create_purchase_request($1, $2, $3, $4, $5, $6) AS id', [branch, kind, prod.id, quantity, customer, note])).rows[0].id);
const requestAct = (user, id, action, reason = null) => run(user, (client) => client.query('SELECT app.purchase_request_action($1, $2, $3)', [id, action, reason]));
const requests = (user, { branch = a.branch1.id, kind = null, status = null } = {}) => run(user, async (client) =>
  (await client.query('SELECT app.purchase_requests($1, $2, $3) AS r', [branch, kind, status])).rows[0].r);
const one = async (id, user = a.admin) => (await requests(user)).requests.find((entry) => entry.id === id);
const suggestion = (user = a.admin) => run(user, async (client) => (await client.query('SELECT app.purchase_suggestion($1) AS r', [a.branch1.id])).rows[0].r);
const events = async (id) => (await ownerPool.query('SELECT kind FROM purchase_request_event WHERE request_id = $1 ORDER BY created_at, id', [id])).rows.map((row) => row.kind);

let supplierOne;
let supplierOneId;
let clerk;
let viewer;
let customer;
let pBought;

async function userWith(name, codes) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Balconista: só lança. Consulta: só vê a sugestão.
  clerk = await userWith('Balconista', ['purchases.request']);
  viewer = await userWith('Consulta', ['purchases.suggest']);
  customer = await run(a.admin, async (client) => (await client.query('SELECT app.create_customer($1::jsonb) AS id', [
    JSON.stringify({ personType: 'individual', document: cpf(), name: 'Maria Encomenda' })])).rows[0].id);
  supplierOne = { cnpj: branchCnpj(randomRoot(), 1), name: `DISTRIBUIDORA UM ${tag()} LTDA` };
  pBought = await product('Já comprado');
  // pBought: comprado do fornecedor um em caixas de 10 (entram 10, custo 10,50 a unidade).
  await run(a.admin, async (client) => {
    const id = await invoice(client, supplierOne, pBought, { quantity: 1, unitPrice: 105, supplierCode: 'UM-BOX' });
    const relation = (await client.query('SELECT product_supplier_id AS id FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows[0].id;
    await client.query('SELECT app.update_product_supplier($1, 10)', [relation]);
    await postInvoice(client, id);
  });
  supplierOneId = (await ownerPool.query('SELECT id FROM supplier WHERE cnpj = $1 AND economic_group_id = $2', [supplierOne.cnpj, a.group.id])).rows[0].id;
});
afterAll(closePools);

describe('anotação de compra e encomenda', () => {
  it('lança a anotação e a encomenda e recusa dados inválidos', async () => {
    const prod = await product('Lançamento');
    const note = await ask(clerk, 'note', prod, { note: '  Três clientes pediram hoje  ' });
    const order = await ask(clerk, 'customer_order', prod, { quantity: 2, customer });
    const list = await requests(a.admin);
    expect(list).toMatchObject({ canRequest: true, canManage: true, seesCustomers: true });
    expect(list.requests.find((entry) => entry.id === note)).toMatchObject({
      kind: 'note', status: 'open', productId: prod.id, quantity: null, customerName: null, note: 'Três clientes pediram hoje',
      requestedBy: clerk.name, orderId: null, canDeliver: false, canDismiss: true, stock: 0,
    });
    expect(list.requests.find((entry) => entry.id === order)).toMatchObject({
      kind: 'customer_order', status: 'open', quantity: 2, customerId: customer, customerName: 'Maria Encomenda', canDeliver: true,
    });
    expect(await events(note)).toEqual(['created']);

    const bad = (kind, options) => expect(ask(a.admin, kind, prod, options)).rejects;
    await bad('other').toSatisfy(hasCode('FA258'));
    await bad('note', { quantity: 1 }).toSatisfy(hasCode('FA258'));
    await bad('note', { customer }).toSatisfy(hasCode('FA258'));
    await bad('note', { note: 'x'.repeat(301) }).toSatisfy(hasCode('FA258'));
    await bad('customer_order', { quantity: 1 }).toSatisfy(hasCode('FA258'));
    await bad('customer_order', { customer }).toSatisfy(hasCode('FA258'));
    await bad('customer_order', { customer, quantity: 0 }).toSatisfy(hasCode('FA258'));
    await bad('customer_order', { customer, quantity: 1.2345 }).toSatisfy(hasCode('FA258'));
    await bad('customer_order', { customer: '019a0000-0000-7000-8000-00000000dead', quantity: 1 }).toSatisfy(hasCode('FA258'));
    await expect(ask(a.admin, 'note', { id: '019a0000-0000-7000-8000-00000000dead' })).rejects.toSatisfy(hasCode('FA970'));
  });

  it('a encomenda soma na sugestão mesmo sem mínimo e máximo; a anotação só destaca', async () => {
    const [ordered, noted, both] = await Promise.all(['Encomendado', 'Anotado', 'Os dois'].map((name) => product(name)));
    await ask(clerk, 'customer_order', ordered, { quantity: 3, customer, note: 'Retira sexta' });
    await ask(clerk, 'customer_order', ordered, { quantity: 2, customer });
    await ask(clerk, 'note', noted, { note: 'Acabou ontem' });
    // both: abaixo do mínimo (faltam 10 para o máximo), com encomenda de 4 e uma anotação.
    await level(both, 5, 10);
    await ask(clerk, 'customer_order', both, { quantity: 4, customer });
    await ask(clerk, 'note', both);
    // pBought: estoque 10, acima do mínimo 2; a encomenda de 15 entra mesmo assim, em caixas de 10.
    await level(pBought, 2, 8);
    await ask(clerk, 'customer_order', pBought, { quantity: 15, customer });

    const result = await suggestion();
    const row = (prod) => result.products.find((entry) => entry.id === prod.id);
    expect(row(ordered)).toMatchObject({
      minimum: null, maximum: null, stock: 0, baseNeeded: 0, requested: 5, customerOrders: 2, notes: 0, needed: 5, suggested: 5, supplierId: null,
    });
    expect(row(ordered).requests).toMatchObject([
      { kind: 'customer_order', quantity: 3, customerName: 'Maria Encomenda', note: 'Retira sexta', requestedBy: clerk.name },
      { kind: 'customer_order', quantity: 2 },
    ]);
    expect(row(both)).toMatchObject({ minimum: 5, maximum: 10, baseNeeded: 10, requested: 4, notes: 1, needed: 14, suggested: 14 });
    expect(row(pBought)).toMatchObject({
      stock: 10, baseNeeded: 0, requested: 15, needed: 15, pack: 10, packs: 2, suggested: 20, supplierId: supplierOneId, total: 210,
    });
    // Só anotado: não entra na conta, vem em "noted" com a quantidade zerada.
    expect(row(noted)).toBeUndefined();
    expect(result.noted.find((entry) => entry.id === noted.id)).toMatchObject({ needed: 0, suggested: 0, notes: 1, requested: 0 });
    expect(result.noted.find((entry) => entry.id === noted.id).requests).toMatchObject([{ kind: 'note', note: 'Acabou ontem', customerName: null }]);
    expect(result.customerOrders).toBeGreaterThanOrEqual(4);
    expect(result.notes).toBeGreaterThanOrEqual(2);
    expect(result.total).toBe(result.products.length);
    // Quem não vê clientes não recebe o nome.
    const seen = (await suggestion(viewer)).products.find((entry) => entry.id === ordered.id);
    expect(seen.requests.every((entry) => entry.customerName === null)).toBe(true);
    expect((await requests(viewer)).requests.every((entry) => entry.customerName === null && entry.customerId === null)).toBe(true);

    // Produto bloqueado na filial: a encomenda ainda aparece; a conta do mínimo, não.
    await ownerPool.query("UPDATE product_branch_status SET status = 'blocked' WHERE product_id = $1 AND branch_id = $2", [both.id, a.branch1.id]);
    expect((await suggestion()).products.find((entry) => entry.id === both.id)).toMatchObject({ baseNeeded: 0, requested: 4, needed: 4 });
  });

  it('pedido enviado tira da sugestão; nota lançada dá como chegada; estorno e cancelamento voltam atrás', async () => {
    const [prod, other] = await Promise.all(['Ciclo', 'Fora do pedido'].map((name) => product(name)));
    const order = await ask(clerk, 'customer_order', prod, { quantity: 6, customer });
    const note = await ask(clerk, 'note', prod);
    const apart = await ask(clerk, 'note', other);
    const id = await create(a.admin, [{ productId: prod.id, quantity: 6 }]);
    // No rascunho o pedido já mostra o que atende; a sugestão continua pedindo.
    expect(item(await detail(a.admin, id), prod)).toMatchObject({ customerOrder: 6, noted: true });
    expect((await suggestion()).products.find((entry) => entry.id === prod.id)).toMatchObject({ requested: 6, drafted: 6 });

    await act(a.admin, id, 'send');
    expect(await one(order)).toMatchObject({ status: 'ordered', orderId: id, canDeliver: true });
    expect(await one(note)).toMatchObject({ status: 'ordered', orderId: id });
    expect((await one(order)).orderNumber).toBeGreaterThan(0);
    expect(await one(apart)).toMatchObject({ status: 'open', orderId: null });
    expect((await suggestion()).products.find((entry) => entry.id === prod.id)).toBeUndefined();
    expect(item(await detail(a.admin, id), prod)).toMatchObject({ customerOrder: 6, noted: true });

    // Enviado por engano: volta tudo.
    await act(a.admin, id, 'reopen');
    expect(await one(order)).toMatchObject({ status: 'open', orderId: null });
    expect(await events(order)).toEqual(['created', 'ordered', 'reopened']);
    await act(a.admin, id, 'send');

    const arrived = await posted(supplierOne, prod, 6);
    expect(await one(order)).toMatchObject({ status: 'arrived', orderId: id, canDeliver: true, canDismiss: true, finishedAt: null });
    const done = await one(note);
    expect(done).toMatchObject({ status: 'arrived', canDismiss: false });
    expect(done.finishedAt).not.toBeNull();
    expect((await requests(a.admin)).toDeliver).toBeGreaterThanOrEqual(1);
    // Pendentes: a encomenda que chegou continua na lista; a anotação que chegou sai.
    const pending = (await requests(a.admin, { status: 'pending' })).requests.map((entry) => entry.id);
    expect(pending).toContain(order);
    expect(pending).not.toContain(note);

    // Nota estornada: o pedido volta a esperar, e as duas voltam para "pedido feito".
    await run(a.admin, (client) => client.query('SELECT app.reverse_purchase_invoice($1, $2)', [arrived, 'Lançada errada']));
    expect(await one(order)).toMatchObject({ status: 'ordered', orderId: id });
    expect(await one(note)).toMatchObject({ status: 'ordered', finishedAt: null });
    // Pedido encerrado sem chegar: voltam a aguardar compra.
    await act(a.admin, id, 'close');
    expect(await one(order)).toMatchObject({ status: 'open', orderId: null });
    expect((await suggestion()).products.find((entry) => entry.id === prod.id)).toMatchObject({ requested: 6 });

    // Chegou sem pedido nenhum (nota lançada direto): também dá como chegada; o cancelamento desfaz.
    await run(a.admin, (client) => postInvoice(client, arrived));
    expect(await one(order)).toMatchObject({ status: 'arrived', orderId: null });
    await run(a.admin, (client) => client.query('SELECT app.cancel_purchase_invoice($1, $2)', [arrived, 'Cancelada pelo fornecedor']));
    expect(await one(order)).toMatchObject({ status: 'open' });
    expect(await one(apart)).toMatchObject({ status: 'open' });
  });

  it('entrega a encomenda e dispensa com motivo', async () => {
    const prod = await product('Entrega');
    const order = await ask(clerk, 'customer_order', prod, { quantity: 1, customer });
    const note = await ask(clerk, 'note', prod);
    const fromAdmin = await ask(a.admin, 'note', prod);
    // Anotação não se entrega.
    await expect(requestAct(clerk, note, 'deliver')).rejects.toSatisfy(hasCode('FA259'));
    await expect(requestAct(clerk, note, 'dismiss')).rejects.toSatisfy(hasCode('FA302'));
    await expect(requestAct(clerk, note, 'dismiss', 'x'.repeat(301))).rejects.toSatisfy(hasCode('FA258'));
    await expect(requestAct(clerk, note, 'explode')).rejects.toSatisfy(hasCode('FA258'));
    // Quem só lança dispensa o que é seu, não o dos outros; quem faz pedidos dispensa qualquer um.
    await expect(requestAct(clerk, fromAdmin, 'dismiss', 'Não precisa')).rejects.toSatisfy(hasCode('FA002'));
    await requestAct(clerk, note, 'dismiss', ' Já tem similar ');
    expect(await one(note)).toMatchObject({ status: 'dismissed', dismissReason: 'Já tem similar', canDismiss: false });
    await expect(requestAct(a.admin, note, 'dismiss', 'De novo')).rejects.toSatisfy(hasCode('FA259'));
    await requestAct(a.admin, fromAdmin, 'dismiss', 'Fora de linha');

    await requestAct(clerk, order, 'deliver');
    const delivered = await one(order);
    expect(delivered).toMatchObject({ status: 'delivered', canDeliver: false, canDismiss: false });
    expect(delivered.finishedAt).not.toBeNull();
    await expect(requestAct(clerk, order, 'deliver')).rejects.toSatisfy(hasCode('FA259'));
    await expect(requestAct(a.admin, order, 'dismiss', 'Tarde demais')).rejects.toSatisfy(hasCode('FA259'));
    expect(await events(order)).toEqual(['created', 'delivered']);
    // Dispensada e entregue não voltam para a sugestão.
    expect((await suggestion()).products.find((entry) => entry.id === prod.id)).toBeUndefined();
    expect((await suggestion()).noted.find((entry) => entry.id === prod.id)).toBeUndefined();
  });

  it('quem lança encomenda busca o cliente e vê o nome, mesmo sem ver o cadastro de clientes', async () => {
    const find = (user, query, branch = a.branch1.id) => run(user, async (client) =>
      (await client.query('SELECT * FROM app.search_request_customers($1, $2)', [branch, query])).rows);
    const found = await find(clerk, 'maria enc');
    expect(found).toEqual([{ id: customer, name: 'Maria Encomenda', document_masked: expect.stringMatching(/\*/) }]);
    expect(await find(clerk, 'ninguém com este nome')).toEqual([]);
    // Não lista o cadastro inteiro, nem para quem não lança, nem em outra filial ou grupo.
    await expect(find(clerk, 'ma')).rejects.toSatisfy(hasCode('FA258'));
    await expect(find(clerk, '   ')).rejects.toSatisfy(hasCode('FA258'));
    await expect(find(viewer, 'maria')).rejects.toSatisfy(hasCode('FA002'));
    await expect(find(clerk, 'maria', a.branch2.id)).rejects.toSatisfy(hasCode('FA002'));
    expect((await find(b.admin, 'maria enc', b.branch1.id)).map((row) => row.id)).not.toContain(customer);
    // O balconista vê o cliente das encomendas da filial.
    const prod = await product('Do balconista');
    const id = await ask(clerk, 'customer_order', prod, { quantity: 1, customer });
    expect(await requests(clerk)).toMatchObject({ seesCustomers: true });
    expect(await one(id, clerk)).toMatchObject({ customerId: customer, customerName: 'Maria Encomenda' });
  });

  it('filtra a lista e respeita as permissões', async () => {
    const notes = await requests(a.admin, { kind: 'note' });
    expect(notes.requests.length).toBeGreaterThan(0);
    expect(notes.requests.every((entry) => entry.kind === 'note')).toBe(true);
    const dismissed = await requests(a.admin, { status: 'dismissed' });
    expect(dismissed.requests.length).toBeGreaterThan(0);
    expect(dismissed.requests.every((entry) => entry.status === 'dismissed')).toBe(true);
    await expect(requests(a.admin, { kind: 'x' })).rejects.toSatisfy(hasCode('FA258'));
    await expect(requests(a.admin, { status: 'x' })).rejects.toSatisfy(hasCode('FA258'));

    expect(await requests(clerk)).toMatchObject({ canRequest: true, canManage: false });
    expect(await requests(viewer)).toMatchObject({ canRequest: false, canManage: false, seesCustomers: false });
    const prod = await product('Permissão');
    await expect(ask(viewer, 'note', prod)).rejects.toSatisfy(hasCode('FA002'));
    await expect(ask(clerk, 'note', prod, { branch: a.branch2.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(requests(clerk, { branch: a.branch2.id })).rejects.toSatisfy(hasCode('FA002'));
    const id = await ask(clerk, 'customer_order', prod, { quantity: 1, customer });
    await expect(requestAct(viewer, id, 'deliver')).rejects.toSatisfy(hasCode('FA002'));
    await expect(requestAct(b.admin, id, 'deliver')).rejects.toSatisfy(hasCode('FA006'));
    await expect(requests(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    const seen = await run(clerk, async (client) => (await client.query('SELECT count(*)::int AS n FROM v_purchase_request WHERE id = $1', [id])).rows[0].n);
    expect(seen).toBe(1);
    const hidden = await run(b.admin, async (client) => (await client.query('SELECT count(*)::int AS n FROM v_purchase_request WHERE id = $1', [id])).rows[0].n);
    expect(hidden).toBe(0);
    // Os perfis da loja ganharam a permissão.
    const { rows } = await ownerPool.query(
      `SELECT count(*)::int AS n FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
        WHERE rp.role_id = $1 AND p.code = 'purchases.request' AND rp.deleted_at IS NULL`, [a.managerRole.id]);
    expect(rows[0].n).toBe(1);
  });
});
