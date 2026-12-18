import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Estoque, fase 6: pedido de compra gravado, baixa pela nota e mercadoria a caminho.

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

let supplierOne;
let supplierTwo;
let supplierOneId;
let supplierTwoId;
let viewer;
let pBox;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Gerente ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2), ($1, $3)', [manager.id, a.branch1.id, a.branch2.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  // Quem só vê a sugestão de compra.
  viewer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Consulta ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Só sugestão ${tag()}`])).rows[0];
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'purchases.suggest'", [role.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [viewer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [viewer.id, role.id, a.branch1.id]);

  supplierOne = { cnpj: branchCnpj(randomRoot(), 1), name: `DISTRIBUIDORA UM ${tag()} LTDA` };
  supplierTwo = { cnpj: branchCnpj(randomRoot(), 1), name: `DISTRIBUIDORA DOIS ${tag()} LTDA` };
  pBox = await product('Em caixa');
  // pBox: comprado do fornecedor um em caixas de 10 a R$ 105 a caixa (entram 10, custo 10,50 a unidade).
  await run(a.admin, async (client) => {
    const id = await invoice(client, supplierOne, pBox, { quantity: 1, unitPrice: 105, supplierCode: 'UM-BOX' });
    const relation = (await client.query('SELECT product_supplier_id AS id FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows[0].id;
    await client.query('SELECT app.update_product_supplier($1, 10)', [relation]);
    await postInvoice(client, id);
  });
  const other = await product('Do fornecedor dois');
  await posted(supplierTwo, other, 1);
  const ids = async (cnpj) => (await ownerPool.query('SELECT id FROM supplier WHERE cnpj = $1 AND economic_group_id = $2', [cnpj, a.group.id])).rows[0].id;
  supplierOneId = await ids(supplierOne.cnpj);
  supplierTwoId = await ids(supplierTwo.cnpj);
});
afterAll(closePools);

describe('pedido de compra', () => {
  it('grava o rascunho com número por filial, embalagem, código e último custo', async () => {
    const plain = await product('Sem compra');
    const id = await create(a.admin, [{ productId: pBox.id, quantity: 20 }, { productId: plain.id, quantity: 5 }]);
    const order = await detail(a.admin, id);
    expect(order).toMatchObject({
      number: 1, status: 'draft', branchId: a.branch1.id, supplierId: supplierOneId, supplierName: supplierOne.name.toUpperCase(),
      sentAt: null, finishedAt: null, canManage: true, total: 210, invoices: [],
    });
    expect(item(order, pBox)).toMatchObject({
      quantity: 20, received: 0, pending: 20, pack: 10, supplierCode: 'UM-BOX', unitCost: 10.5, total: 210, stock: 10, barcode: pBox.code,
    });
    expect(item(order, plain)).toMatchObject({ quantity: 5, pack: 1, supplierCode: null, unitCost: null, total: null });
    expect(order.events).toMatchObject([{ kind: 'created', userName: a.admin.name, invoiceNumber: null }]);
    // O número segue por filial.
    const second = await create(a.admin, []);
    expect((await detail(a.admin, second)).number).toBe(2);
    expect((await detail(a.admin, await create(a.admin, [], { branch: a.branch2.id }))).number).toBe(1);
  });

  it('recusa dados inválidos', async () => {
    const bad = (items, options) => expect(create(a.admin, items, options)).rejects;
    await bad([{ productId: pBox.id, quantity: 0 }]).toSatisfy(hasCode('FA256'));
    await bad([{ productId: pBox.id, quantity: 1.2345 }]).toSatisfy(hasCode('FA256'));
    await bad([{ productId: pBox.id, quantity: 'x' }]).toSatisfy(hasCode('FA256'));
    await bad([{ productId: pBox.id, quantity: 1 }, { productId: pBox.id, quantity: 2 }]).toSatisfy(hasCode('FA256'));
    await bad({ productId: pBox.id }).toSatisfy(hasCode('FA256'));
    await bad([{ productId: '019a0000-0000-7000-8000-00000000dead', quantity: 1 }]).toSatisfy(hasCode('FA970'));
    await bad([], { supplier: '019a0000-0000-7000-8000-00000000dead' }).toSatisfy(hasCode('FA256'));
    // Fornecedor de outro grupo não serve.
    await expect(create(b.admin, [], { branch: b.branch1.id })).rejects.toSatisfy(hasCode('FA256'));
  });

  it('altera só o rascunho e envia só com produtos', async () => {
    const [one, two, three] = await Promise.all(['Um', 'Dois', 'Três'].map((name) => product(name)));
    const id = await create(a.admin, [{ productId: one.id, quantity: 3 }, { productId: two.id, quantity: 4 }]);
    await update(a.admin, id, [{ productId: one.id, quantity: 6 }, { productId: three.id, quantity: 1.5 }]);
    let order = await detail(a.admin, id);
    expect(order.items.map((entry) => [entry.productId, entry.quantity]).sort()).toEqual([[one.id, 6], [three.id, 1.5]].sort());
    // Tirar e pôr de volta o mesmo produto.
    await update(a.admin, id, [{ productId: two.id, quantity: 2 }]);
    expect((await detail(a.admin, id)).items.map((entry) => entry.productId)).toEqual([two.id]);

    const empty = await create(a.admin, []);
    await expect(act(a.admin, empty, 'send')).rejects.toSatisfy(hasCode('FA256'));
    await expect(act(a.admin, id, 'explode')).rejects.toSatisfy(hasCode('FA256'));
    await act(a.admin, id, 'send');
    order = await detail(a.admin, id);
    expect(order.status).toBe('sent');
    expect(order.sentAt).not.toBeNull();
    await expect(update(a.admin, id, [{ productId: two.id, quantity: 9 }])).rejects.toSatisfy(hasCode('FA257'));
    await expect(act(a.admin, id, 'send')).rejects.toSatisfy(hasCode('FA257'));
    // Enviado por engano volta para rascunho; rascunho não se encerra.
    await act(a.admin, id, 'reopen');
    expect(await detail(a.admin, id)).toMatchObject({ status: 'draft', sentAt: null });
    await expect(act(a.admin, id, 'close')).rejects.toSatisfy(hasCode('FA257'));
    await act(a.admin, id, 'cancel');
    order = await detail(a.admin, id);
    expect(order.status).toBe('cancelled');
    expect(order.events.map((event) => event.kind)).toEqual(['created', 'sent', 'reopened', 'cancelled']);
    await expect(act(a.admin, id, 'send')).rejects.toSatisfy(hasCode('FA257'));
  });

  it('a nota lançada dá baixa do pedido mais antigo para o mais novo, e o estorno desfaz', async () => {
    const prod = await product('Baixa');
    const older = await sent([{ productId: prod.id, quantity: 5 }]);
    const newer = await sent([{ productId: prod.id, quantity: 5 }]);
    const draft = await create(a.admin, [{ productId: prod.id, quantity: 5 }]);
    const elsewhere = await sent([{ productId: prod.id, quantity: 5 }], { supplier: supplierTwoId });

    const note = await posted(supplierOne, prod, 8);
    let first = await detail(a.admin, older);
    let second = await detail(a.admin, newer);
    expect(first.status).toBe('received');
    expect(first.finishedAt).not.toBeNull();
    expect(item(first, prod)).toMatchObject({ received: 5, pending: 0 });
    expect(first.invoices).toMatchObject([{ id: note, products: 1, quantity: 5 }]);
    expect(first.events.at(-1)).toMatchObject({ kind: 'receipt' });
    expect(first.events.at(-1).invoiceNumber).not.toBeNull();
    expect(second.status).toBe('partial');
    expect(item(second, prod)).toMatchObject({ received: 3, pending: 2 });
    // Rascunho e pedido de outro fornecedor não recebem baixa.
    expect(item(await detail(a.admin, draft), prod).received).toBe(0);
    expect(await detail(a.admin, elsewhere)).toMatchObject({ status: 'sent', invoices: [] });
    // Com baixa, não cancela nem volta para rascunho.
    await expect(act(a.admin, newer, 'cancel')).rejects.toSatisfy(hasCode('FA257'));
    await expect(act(a.admin, newer, 'reopen')).rejects.toSatisfy(hasCode('FA257'));

    await run(a.admin, (client) => client.query('SELECT app.reverse_purchase_invoice($1, $2)', [note, 'Lançada na filial errada']));
    first = await detail(a.admin, older);
    second = await detail(a.admin, newer);
    expect(first).toMatchObject({ status: 'sent', finishedAt: null, invoices: [] });
    expect(item(first, prod).received).toBe(0);
    expect(second).toMatchObject({ status: 'sent', invoices: [] });
    expect(first.events.at(-1).kind).toBe('receipt_reversed');
    const { rows } = await ownerPool.query('SELECT count(*)::int AS total, count(deleted_at)::int AS undone FROM purchase_order_receipt WHERE invoice_id = $1', [note]);
    expect(rows[0]).toEqual({ total: 2, undone: 2 });

    // Lançada de novo, a baixa volta; o que vem a mais que os pedidos não mexe em nada.
    await run(a.admin, (client) => postInvoice(client, note));
    expect((await detail(a.admin, newer)).status).toBe('partial');
    await posted(supplierOne, prod, 30);
    second = await detail(a.admin, newer);
    expect(second.status).toBe('received');
    expect(item(second, prod)).toMatchObject({ received: 5, pending: 0 });
    expect(second.invoices).toHaveLength(2);
  });

  it('o cancelamento da nota também desfaz a baixa, e o pedido encerrado fica encerrado', async () => {
    const [one, two] = await Promise.all(['Chegou', 'Faltou'].map((name) => product(name)));
    const id = await sent([{ productId: one.id, quantity: 4 }, { productId: two.id, quantity: 6 }]);
    const note = await posted(supplierOne, one, 4);
    expect(await detail(a.admin, id)).toMatchObject({ status: 'partial' });
    await act(a.admin, id, 'close');
    let order = await detail(a.admin, id);
    expect(order.status).toBe('closed');
    expect(order.finishedAt).not.toBeNull();
    await expect(act(a.admin, id, 'close')).rejects.toSatisfy(hasCode('FA257'));
    // Encerrado não recebe mais baixa.
    await posted(supplierOne, two, 6);
    expect(item(await detail(a.admin, id), two).received).toBe(0);
    await run(a.admin, (client) => client.query('SELECT app.cancel_purchase_invoice($1, $2)', [note, 'Nota cancelada pelo fornecedor']));
    order = await detail(a.admin, id);
    expect(order).toMatchObject({ status: 'closed', invoices: [] });
    expect(item(order, one).received).toBe(0);
  });

  it('pedido enviado conta como mercadoria a caminho na sugestão, sem contar duas vezes a nota em conferência', async () => {
    const prod = await product('A caminho');
    await level(prod, 15, 40);
    const id = await create(a.admin, [{ productId: prod.id, quantity: 10 }]);
    // Rascunho só avisa.
    expect(await suggested(prod)).toMatchObject({ stock: 0, incoming: 0, ordered: 0, drafted: 10, needed: 40 });
    await act(a.admin, id, 'send');
    expect(await suggested(prod)).toMatchObject({ incoming: 10, ordered: 10, drafted: 0, needed: 30 });
    // A nota do mesmo fornecedor em conferência é a entrega do pedido: vale o maior dos dois.
    const note = await run(a.admin, (client) => invoice(client, supplierOne, prod, { quantity: 6, unitPrice: 4, supplierCode: 'UM-WAY' }));
    expect(await suggested(prod)).toMatchObject({ incoming: 10, ordered: 10 });
    // A de outro fornecedor soma.
    await run(a.admin, (client) => invoice(client, supplierTwo, prod, { quantity: 3, unitPrice: 4, supplierCode: 'DOIS-WAY' }));
    expect(await suggested(prod)).toMatchObject({ incoming: 13, ordered: 10, needed: 27 });
    // Lançada a nota de 6: estoque 6, restam 4 do pedido e 3 da outra nota.
    await run(a.admin, (client) => postInvoice(client, note));
    expect(await suggested(prod)).toMatchObject({ stock: 6, incoming: 7, ordered: 4, needed: 27 });
    // Encerrado o pedido, o saldo dele deixa de contar.
    await act(a.admin, id, 'close');
    expect(await suggested(prod)).toMatchObject({ stock: 6, incoming: 3, ordered: 0, needed: 31 });
  });

  it('lista por situação e fornecedor', async () => {
    const all = await list(a.admin);
    expect(all.canManage).toBe(true);
    expect(all.total).toBe(all.orders.length);
    expect(all.orders.map((order) => order.number)).toEqual([...all.orders.map((order) => order.number)].sort((x, y) => y - x));
    expect(all.suppliers.map((supplier) => supplier.id).sort()).toEqual([supplierOneId, supplierTwoId].sort());
    const open = await list(a.admin, { status: 'open' });
    expect(open.orders.length).toBeGreaterThan(0);
    expect(open.orders.every((order) => ['draft', 'sent', 'partial'].includes(order.status))).toBe(true);
    const closed = await list(a.admin, { status: 'closed' });
    expect(closed.orders.length).toBeGreaterThan(0);
    expect(closed.orders.every((order) => order.status === 'closed')).toBe(true);
    const two = await list(a.admin, { supplier: supplierTwoId });
    expect(two.orders).toHaveLength(1);
    expect(two.orders[0]).toMatchObject({ supplierName: supplierTwo.name.toUpperCase(), status: 'sent', products: 1, pending: 1 });
    await expect(list(a.admin, { status: 'nada' })).rejects.toSatisfy(hasCode('FA256'));
  });

  it('só quem faz pedidos grava; quem vê a sugestão só consulta', async () => {
    const id = await create(manager, [{ productId: pBox.id, quantity: 10 }]);
    await expect(create(manager, [], { branch: a.branch2.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(create(viewer, [])).rejects.toSatisfy(hasCode('FA002'));
    expect(await detail(viewer, id)).toMatchObject({ canManage: false, status: 'draft' });
    expect((await list(viewer)).canManage).toBe(false);
    await expect(act(viewer, id, 'send')).rejects.toSatisfy(hasCode('FA002'));
    await expect(update(viewer, id, [])).rejects.toSatisfy(hasCode('FA002'));
    await expect(list(viewer, { branch: a.branch2.id })).rejects.toSatisfy(hasCode('FA002'));
    // Outro grupo não enxerga o pedido.
    await expect(detail(b.admin, id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(act(b.admin, id, 'send')).rejects.toSatisfy(hasCode('FA006'));
    await expect(list(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    // As tabelas só aparecem para as filiais permitidas.
    const seen = await run(viewer, async (client) => (await client.query('SELECT count(*)::int AS n FROM v_purchase_order WHERE branch_id = $1', [a.branch2.id])).rows[0].n);
    expect(seen).toBe(0);
    const mine = await run(viewer, async (client) => (await client.query('SELECT count(*)::int AS n FROM v_purchase_order WHERE id = $1', [id])).rows[0].n);
    expect(mine).toBe(1);
    // Perfis que já lançavam nota ganharam a permissão.
    const { rows } = await ownerPool.query(
      `SELECT count(*)::int AS n FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
        WHERE rp.role_id = $1 AND p.code = 'purchases.order' AND rp.deleted_at IS NULL`, [a.managerRole.id]);
    expect(rows[0].n).toBe(1);
  });
});
