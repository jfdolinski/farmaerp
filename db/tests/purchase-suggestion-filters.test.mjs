import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Sugestão de compra com filtros, várias filiais e as quatro bases de cálculo.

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
const level = (prod, minimum, maximum, branch = a.branch1.id, locked = false) => ownerPool.query(
  'INSERT INTO product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum, locked) VALUES ($1, $2, $3, $4, $5, $6)',
  [a.group.id, branch, prod.id, minimum, maximum, locked]);
const receive = (prod, quantity, branch = a.branch1.id) => ownerPool.query(
  "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at) VALUES ($1, $2, $3, 'adjustment', $4, 'teste da sugestão', now())",
  [a.group.id, branch, prod.id, quantity]);
const list = async (filters = {}, user = a.admin) => run(user, async (client) =>
  (await client.query('SELECT app.purchase_suggestion_list($1::jsonb) AS r', [JSON.stringify({ branches: [a.branch1.id], ...filters })])).rows[0].r);
const options = (user = a.admin) => run(user, async (client) => (await client.query('SELECT app.purchase_suggestion_options() AS r')).rows[0].r);
const row = (result, prod, branch = a.branch1.id) => result.lines.find((line) => line.productId === prod.id && line.branchId === branch);
const ids = (result) => [...new Set(result.lines.map((line) => line.productId))].sort();
const sorted = (...items) => items.map((item) => item.id).sort();
/** Venda importada: conta como venda sem precisar de caixa aberto. */
async function sold(prod, quantity, daysAgo, branch = a.branch1.id) {
  const at = new Date(Date.now() - daysAgo * 86400000);
  const sale = (await ownerPool.query(
    `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml)
     VALUES ($1, $2, $3, $4, '65', 1, $5, $6, $7, 0, $7, 0, $8) RETURNING id`,
    [a.group.id, branch, job, String(randomInt(1e9)).padStart(44, '7'), 1 + randomInt(1e6), at, quantity * 10, `<nfeProc>${'<x/>'.repeat(40)}</nfeProc>`])).rows[0].id;
  await ownerPool.query(
    'INSERT INTO imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total) VALUES ($1, $2, 1, $3, $4, 10, 0, $5)',
    [a.group.id, sale, prod.id, quantity, quantity * 10]);
}
const link = (prod, supplier, code, fraction = null) => ownerPool.query(
  'INSERT INTO product_supplier (economic_group_id, product_id, supplier_id, supplier_code, fraction_quantity) VALUES ($1, $2, $3, $4, $5)',
  [a.group.id, prod.id, supplier, code, fraction]);

let job;
let low;
let middle;
let full;
let seller;
let bare;
let service;
let blocked;
let alfa;
let beta;
let commission;
let pricing;
let family;
let leaf;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Vê a sugestão só na filial 1, sem ver vendas nem gravar pedido.
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Comprador ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Só sugestão ${tag()}`])).rows[0];
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'purchases.suggest'", [role.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2), ($1, $3)', [manager.id, a.branch1.id, a.branch2.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, role.id, a.branch1.id]);
  job = (await ownerPool.query(
    "INSERT INTO document_import (economic_group_id, file_name, size_bytes, received_bytes, status, created_by) VALUES ($1, 'sug.zip', 1, 1, 'done', $2) RETURNING id",
    [a.group.id, a.admin.id])).rows[0].id;
  [low, middle, full, seller, bare, service, blocked] = await Promise.all(
    ['Abaixo', 'Entre', 'Cheio', 'Vendido', 'Sem cadastro', 'Serviço', 'Bloqueado'].map((name) => product(name)));
  await ownerPool.query("UPDATE product SET kind = 'service' WHERE id = $1", [service.id]);

  const one = { cnpj: branchCnpj(randomRoot(), 1), name: 'ALFA DISTRIBUIDORA LTDA' };
  const two = { cnpj: branchCnpj(randomRoot(), 1), name: 'BETA DISTRIBUIDORA LTDA' };
  // low: comprado do beta em caixa de 10 (entram 10, custo 5) e com mais 3 a caminho.
  await run(a.admin, async (client) => {
    const id = await invoice(client, two, low, { quantity: 1, unitPrice: 50, supplierCode: 'BETA-LOW' });
    const relation = (await client.query('SELECT product_supplier_id AS id FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows[0].id;
    await client.query('SELECT app.update_product_supplier($1, 10)', [relation]);
    await postInvoice(client, id);
  });
  await run(a.admin, (client) => invoice(client, one, full, { quantity: 3, unitPrice: 5, supplierCode: 'ALFA-FULL' }));
  const supplier = async (cnpj) => (await ownerPool.query('SELECT id FROM supplier WHERE cnpj = $1 AND economic_group_id = $2', [cnpj, a.group.id])).rows[0].id;
  [alfa, beta] = [await supplier(one.cnpj), await supplier(two.cnpj)];
  // O alfa também vende o low, em caixa de 12 e com dois códigos.
  await link(low, alfa, 'ALFA-LOW-1', 6);
  await link(low, alfa, 'ALFA-LOW-2', 12);
  await link(middle, alfa, 'ALFA-MID');

  await level(low, 15, 30);
  await level(low, 2, 8, a.branch2.id);
  await receive(middle, 7);
  await level(middle, 5, 10);
  await receive(full, 20);
  await level(full, 5, 10);
  await receive(seller, 2);
  await sold(seller, 9, 5);
  await sold(seller, 100, 60);
  await level(blocked, 5, 10);
  await ownerPool.query("UPDATE product_branch_status SET status = 'blocked' WHERE product_id = $1 AND branch_id = $2", [blocked.id, a.branch1.id]);

  const group = async (kind, name) => (await ownerPool.query('INSERT INTO product_group (economic_group_id, kind, name) VALUES ($1, $2, $3) RETURNING id', [a.group.id, kind, name])).rows[0].id;
  [commission, pricing, family] = [await group('commission', 'Comissão 3'), await group('pricing', 'Genéricos'), await group('price_family', 'Dipironas')];
  leaf = await run(a.admin, async (client) => {
    let parent = null;
    for (const name of ['Medicamentos', 'Dor', 'Analgésicos']) parent = (await client.query('SELECT app.create_product_category($1, $2) AS id', [parent, name])).rows[0].id;
    return parent;
  });
  await ownerPool.query('UPDATE product SET category_id = $2, commission_group_id = $3, own_manufacturer = $4 WHERE id = $1', [low.id, leaf, commission, 'Laboratório Ágil']);
  await ownerPool.query('UPDATE product SET category_id = $2, pricing_group_id = $3, price_family_id = $4, own_manufacturer = $5 WHERE id = $1', [middle.id, leaf, pricing, family, 'LABORATORIO AGIL']);
});
afterAll(closePools);

describe('sugestão de compra com filtros', () => {
  it('as quatro bases: mínimo, máximo, vendas e todos', async () => {
    const minimum = await list();
    expect(ids(minimum)).toEqual(sorted(low));
    // 10 em estoque; faltam 20 para o máximo de 30.
    expect(row(minimum, low)).toMatchObject({ stock: 10, incoming: 0, needed: 20, supplierId: beta, lastCost: 5, branchName: a.branch1.name });

    const maximum = await list({ basis: 'maximum' });
    expect(ids(maximum)).toEqual(sorted(low, middle));
    expect(row(maximum, middle)).toMatchObject({ needed: 3, suggested: 3, supplierId: null });

    // Vendeu 9 em 30 dias e tem 2: compra 7. As vendas de 60 dias só entram num período maior.
    const sales = await list({ basis: 'sales' });
    expect(ids(sales)).toEqual(sorted(seller));
    expect(row(sales, seller)).toMatchObject({ sold: 9, stock: 2, baseNeeded: 7, needed: 7, suggested: 7 });
    const day = (n) => new Date(Date.now() - n * 86400000).toISOString().slice(0, 10);
    expect(row(await list({ basis: 'sales', from: day(70), to: day(0) }), seller)).toMatchObject({ sold: 109, needed: 107 });

    // Todos os ativos da filial, menos serviço e bloqueado; a regra do mínimo só preenche quem precisa.
    const all = await list({ basis: 'all' });
    expect(ids(all)).toEqual(sorted(low, middle, full, seller, bare));
    expect(row(all, low).suggested).toBe(20);
    expect(row(all, middle).suggested).toBe(0);
    expect(row(all, seller)).toMatchObject({ sold: 9, minimum: 0, maximum: 0 });
    expect(all).toMatchObject({ total: 5, products: 5 });
  });

  it('várias filiais: uma linha por produto e filial', async () => {
    const result = await list({ branches: [a.branch1.id, a.branch2.id] });
    expect(result).toMatchObject({ total: 2, products: 1 });
    expect(row(result, low, a.branch2.id)).toMatchObject({ stock: 0, needed: 8, branchName: a.branch2.name, supplierId: null, lastCost: null });
    // A mesma filial repetida não dobra nada.
    expect(row(await list({ branches: [a.branch1.id, a.branch1.id] }), low)).toMatchObject({ stock: 10, needed: 20 });
  });

  it('cada filtro, e os filtros juntos', async () => {
    const all = (filters) => list({ basis: 'all', ...filters });
    expect(ids(await all({ categories: [leaf] }))).toEqual(sorted(low, middle));
    expect(ids(await all({ commissionGroups: [commission] }))).toEqual(sorted(low));
    expect(ids(await all({ pricingGroups: [pricing] }))).toEqual(sorted(middle));
    expect(ids(await all({ priceFamilies: [family] }))).toEqual(sorted(middle));
    // O mesmo fabricante escrito de dois jeitos.
    expect(ids(await all({ manufacturers: ['laboratorio agil'] }))).toEqual(sorted(low, middle));
    expect(ids(await all({ categories: [leaf], commissionGroups: [commission], pricingGroups: [pricing] }))).toEqual([]);
    expect(ids(await all({ q: bare.code }))).toEqual(sorted(bare));
    expect(ids(await all({ q: 'sem cadastro' }))).toEqual(sorted(bare));
    // Lista vazia não filtra.
    expect(ids(await all({ categories: [], suppliers: [] }))).toHaveLength(5);
  });

  it('fornecedor: só quem tem o código cadastrado, com a embalagem de cada um', async () => {
    const both = await list({ suppliers: [alfa, beta] });
    // Vale o da última compra; o alfa aparece uma vez só, pelo código mais novo.
    expect(row(both, low)).toMatchObject({ supplierId: beta });
    expect(both.lines).toHaveLength(1);
    expect(row(both, low).suppliers).toEqual([
      expect.objectContaining({ id: alfa, code: 'ALFA-LOW-2', pack: 12, packs: 2, suggested: 24 }),
      expect.objectContaining({ id: beta, code: 'BETA-LOW', pack: 10, packs: 2, suggested: 20 }),
    ]);
    // Só o alfa marcado: vai para ele, mesmo com a última compra no beta.
    const one = await list({ suppliers: [alfa] });
    expect(row(one, low)).toMatchObject({ supplierId: alfa });
    expect(row(one, low).suppliers.map((s) => s.id)).toEqual([alfa]);
    expect(ids(await list({ basis: 'all', suppliers: [beta] }))).toEqual(sorted(low));
  });

  it('a mercadoria a caminho é a mesma da conta por produto', async () => {
    const { rows } = await ownerPool.query('SELECT * FROM app.purchase_incoming_by_product($1)', [[a.branch1.id, a.branch2.id]]);
    expect(rows.length).toBeGreaterThan(0);
    for (const entry of rows) {
      const { rows: [single] } = await ownerPool.query('SELECT * FROM app.purchase_incoming($1, $2)', [entry.branch_id, entry.product_id]);
      expect([Number(entry.incoming), Number(entry.ordered)]).toEqual([Number(single.incoming), Number(single.ordered)]);
    }
    expect(row(await list({ basis: 'all' }), full).incoming).toBe(3);
  });

  it('movimentações do produto: a entrada pela nota de compra leva até a nota', async () => {
    const movements = async (user) => run(user, async (client) => (await client.query('SELECT app.product_stock_movements($1) AS r', [low.id])).rows[0].r);
    const { items } = await movements(a.admin);
    const { rows: [note] } = await ownerPool.query(
      "SELECT i.id, i.number::text AS label FROM purchase_invoice i JOIN purchase_invoice_item it ON it.invoice_id = i.id WHERE it.product_id = $1 AND i.status = 'posted'", [low.id]);
    expect(items).toEqual([expect.objectContaining({ movement_type: 'invoice', quantity: 10, balance: 10, document: { kind: 'purchase_invoice', id: note.id, label: note.label } })]);
    // Quem não vê o estoque não vê as movimentações.
    expect(await movements(manager)).toEqual({ total: 0, items: [] });
  });

  it('encomenda soma em qualquer base; anotação aparece sem quantidade', async () => {
    const customer = (await ownerPool.query("INSERT INTO customer (economic_group_id, person_type, document, name) VALUES ($1, 'individual', '11144477735', 'CLIENTE DA ENCOMENDA') RETURNING id", [a.group.id])).rows[0].id;
    const ask = (kind, prod, quantity, who, note) => run(a.admin, (client) =>
      client.query('SELECT app.create_purchase_request($1, $2, $3, $4, $5, $6)', [a.branch1.id, kind, prod.id, quantity, who, note]));
    await ask('note', full, null, null, 'Pediram no balcão');
    await ask('customer_order', low, 4, customer, null);
    const result = await list();
    expect(ids(result)).toEqual(sorted(low, full));
    expect(row(result, low)).toMatchObject({ baseNeeded: 20, requested: 4, customerOrders: 1, needed: 24, suppliers: expect.arrayContaining([expect.objectContaining({ id: beta, suggested: 30 })]) });
    expect(row(await list({ basis: 'sales' }), low)).toMatchObject({ baseNeeded: 0, needed: 4, suppliers: expect.arrayContaining([expect.objectContaining({ id: beta, suggested: 10 })]) });
    expect(row(result, full)).toMatchObject({ notes: 1, needed: 0, suggested: 0, requests: [expect.objectContaining({ kind: 'note' })] });
  });

  it('estoque negativo: volta a zero; nas vendas, só quem vendeu e vale o maior', async () => {
    const [still, moved] = await Promise.all(['Negativo parado', 'Negativo vendido'].map((name) => product(name)));
    for (const [prod, quantity] of [[still, -3], [moved, -8]]) {
      await ownerPool.query(
        `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at, negative_allowed_by)
         VALUES ($1, $2, $3, 'adjustment', $4, 'teste do negativo', now(), $5)`, [a.group.id, a.branch1.id, prod.id, quantity, a.admin.id]);
    }
    await sold(moved, 5, 0);
    await sold(still, 4, 40);
    const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
    const day = await list({ basis: 'sales', from: today, to: today });
    // Sem venda no dia: fora da lista. Vendeu 5 e está em -8: vale o maior, 8 para voltar a zero.
    expect(row(day, still)).toBeUndefined();
    expect(row(day, moved)).toMatchObject({ sold: 5, stock: -8, needed: 8, decidedBy: 'stock' });
    // Tudo zerado e negativo: as outras três listas pedem o que falta para zerar.
    for (const basis of ['minimum', 'maximum', 'all']) {
      expect(row(await list({ basis }), still)).toMatchObject({ stock: -3, minimum: 0, maximum: 0, financing: 0, facing: 0, needed: 3, decidedBy: 'stock' });
    }
    // Vendido no período maior: entra, só com o que vendeu.
    const older = new Date(Date.now() - 50 * 86400000).toISOString().slice(0, 10);
    expect(row(await list({ basis: 'sales', from: older, to: today }), still)).toMatchObject({ sold: 4, needed: 4, decidedBy: 'sold' });
  });

  it('desconsiderar o negativo: conta como zero nas quatro bases, e a coluna continua com o valor real', async () => {
    const [empty, filled] = await Promise.all(['Negativo zerado', 'Negativo com máximo'].map((name) => product(name)));
    for (const prod of [empty, filled]) {
      await ownerPool.query(
        `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at, negative_allowed_by)
         VALUES ($1, $2, $3, 'adjustment', -8, 'teste do negativo', now(), $4)`, [a.group.id, a.branch1.id, prod.id, a.admin.id]);
    }
    await level(filled, 2, 5);
    await sold(empty, 3, 1);
    const normal = await list();
    expect(normal.ignoreNegative).toBe(false);
    expect(row(normal, empty)).toMatchObject({ needed: 8, decidedBy: 'stock' });
    expect(row(normal, filled)).toMatchObject({ needed: 13 });
    for (const basis of ['minimum', 'maximum', 'all']) {
      const result = await list({ basis, ignoreNegative: true });
      expect(result.ignoreNegative).toBe(true);
      expect(row(result, filled)).toMatchObject({ stock: -8, needed: 5, decidedBy: 'maximum' });
      if (basis === 'all') expect(row(result, empty)).toMatchObject({ stock: -8, needed: 0, decidedBy: null });
      else expect(row(result, empty)).toBeUndefined();
    }
    // Nas vendas: sem a opção vale o maior (8 para zerar); com ela, só o vendido.
    expect(row(await list({ basis: 'sales' }), empty)).toMatchObject({ needed: 8, decidedBy: 'stock' });
    expect(row(await list({ basis: 'sales', ignoreNegative: true }), empty)).toMatchObject({ needed: 3, decidedBy: 'sold' });
  });

  it('curva ABC: vale a de cada filial, na lista e nas combinações das caixas', async () => {
    const prod = await product('Com curva');
    for (const [branch, curve] of [[a.branch1.id, 'A'], [a.branch2.id, 'C']]) {
      await ownerPool.query(
        'INSERT INTO product_abc (economic_group_id, branch_id, product_id, curve, quantity, working_days, monthly_average, calculated_at) VALUES ($1, $2, $3, $4, 1, 30, 1, now())',
        [a.group.id, branch, prod.id, curve]);
    }
    const both = (curves) => list({ basis: 'all', branches: [a.branch1.id, a.branch2.id], curves });
    const onlyA = await both(['A']);
    expect(onlyA).toMatchObject({ total: 1, products: 1 });
    expect(row(onlyA, prod)).toMatchObject({ curve: 'A' });
    expect(row(await both(['C']), prod, a.branch2.id)).toMatchObject({ curve: 'C' });
    expect((await both(['A', 'C'])).total).toBe(2);
    expect((await both(['B'])).total).toBe(0);
    const none = await both(['none']);
    expect(ids(none)).toContain(bare.id);
    expect(ids(none)).not.toContain(prod.id);
    expect((await both([])).total).toBe(none.total + 2);
    // Posição da filial × 4 + a letra.
    const { branches, combos } = await options();
    const at = (branch, letter) => branches.findIndex((x) => x.id === branch) * 4 + letter;
    expect(combos.filter((combo) => combo[7].length > 0).map((combo) => [combo[0], combo[7]]))
      .toEqual([[1, [at(a.branch1.id, 0), at(a.branch2.id, 2)].sort((x, y) => x - y)]]);
  });

  it('faceamento e financiamento: vale o maior dos quatro, com quem decidiu', async () => {
    const shelf = (items, user = a.admin) => run(user, async (client) =>
      (await client.query('SELECT app.set_stock_shelf($1, $2::jsonb) AS n', [a.branch1.id, JSON.stringify(items)])).rows[0].n);
    const prod = await product('Prateleira');
    await receive(prod, 1);
    await level(prod, 2, 5);
    const item = (financing, facing, id = prod.id) => ({ productId: id, financing, facing });
    expect(await shelf([item(0, 6)])).toBe(1);
    // De novo o mesmo: nada muda e nada vai para o histórico.
    expect(await shelf([item(0, 6)])).toBe(0);
    expect(row(await list(), prod)).toMatchObject({ minimum: 2, maximum: 5, facing: 6, needed: 5, decidedBy: 'facing' });
    await ownerPool.query('UPDATE product_stock_level SET maximum = 10 WHERE product_id = $1', [prod.id]);
    await shelf([item(5, 6)]);
    // Financiamento não soma: 10 − 1.
    expect(row(await list(), prod)).toMatchObject({ needed: 9, decidedBy: 'maximum' });
    await shelf([item(15, 6)]);
    expect(row(await list(), prod)).toMatchObject({ needed: 14, decidedBy: 'financing' });
    // Só financiamento: não está no mínimo, mas está abaixo do maior valor.
    const only = await product('Só financiamento');
    await receive(only, 1);
    expect(await shelf([item(4, 0, only.id), item(15, 6)])).toBe(1);
    expect(row(await list(), only)).toBeUndefined();
    expect(row(await list({ basis: 'maximum' }), only)).toMatchObject({ minimum: 0, maximum: 0, needed: 3, decidedBy: 'financing' });
    // Cadastro do produto: os quatro valores e o histórico; na outra filial, tudo zero.
    const levels = await run(a.admin, async (client) => (await client.query('SELECT * FROM app.product_stock_levels($1)', [prod.id])).rows);
    const here = levels.find((r) => r.branch_id === a.branch1.id);
    expect(here).toMatchObject({ minimum: 2, maximum: 10, financing: 15, facing: 6 });
    expect(here.history).toHaveLength(3);
    expect(here.history[0]).toMatchObject({ reason: 'shelf', fromFinancing: 5, toFinancing: 15, fromFacing: 6, toFacing: 6 });
    expect(levels.find((r) => r.branch_id === a.branch2.id)).toMatchObject({ minimum: 0, maximum: 0, financing: 0, facing: 0 });
    // A lista da tela de configurações: pesquisa, só os preenchidos e categoria em qualquer nível.
    const shelfList = (filters, user = a.admin) => run(user, async (client) =>
      (await client.query('SELECT app.stock_shelf_products($1, $2::jsonb) AS r', [a.branch1.id, JSON.stringify(filters)])).rows[0].r);
    const listed = (result) => result.products.map((r) => r.id).sort();
    const filled = await shelfList({ filled: true });
    expect(listed(filled)).toEqual(sorted(prod, only));
    expect(filled).toMatchObject({ total: 2, canManage: true });
    expect(filled.products.find((r) => r.id === prod.id)).toMatchObject({ minimum: 2, maximum: 10, financing: 15, facing: 6, stock: 1, curve: null, department: null });
    expect(listed(await shelfList({ q: only.code }))).toEqual([only.id]);
    const { rows: [tree] } = await ownerPool.query('SELECT c.parent_id AS category, up.parent_id AS department FROM product_category c JOIN product_category up ON up.id = c.parent_id WHERE c.id = $1', [leaf]);
    for (const category of [leaf, tree.category, tree.department]) expect(listed(await shelfList({ category }))).toEqual(sorted(low, middle));
    // Sem filtro: todos os ativos com estoque; bloqueado e serviço ficam de fora, e quem nunca teve valor aparece com zero.
    const everything = await shelfList({});
    expect(listed(everything)).not.toContain(blocked.id);
    expect(listed(everything)).not.toContain(service.id);
    expect(everything.products.find((r) => r.id === bare.id)).toMatchObject({ minimum: 0, maximum: 0, financing: 0, facing: 0, locked: false });
    await expect(shelfList({}, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(shelfList({}, b.admin)).rejects.toSatisfy(hasCode('FA002'));
    // Tudo ou nada, e só quem configura a curva ABC da filial.
    for (const bad of [[], [item(-1, 0)], [item(1.5, 0)], [item(0, 10_000_000)], [item(0, 1), item(0, 2)], [item(0, 1), item(0, 1, a.branch1.id)], 'x']) {
      await expect(shelf(bad)).rejects.toSatisfy(hasCode('FA412'));
    }
    await expect(shelf([item(1, 1)], manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(shelf([item(1, 1)], b.admin)).rejects.toSatisfy(hasCode('FA002'));
    expect(row(await list(), prod)).toMatchObject({ financing: 15, facing: 6 });
  });

  it('validade do faceamento e do financiamento: vencido conta como zero, hoje ainda vale', async () => {
    const item = await product('Com validade');
    const day = async (offset) => (await ownerPool.query(
      "SELECT to_char((now() AT TIME ZONE 'America/Sao_Paulo')::date + $1::integer, 'YYYY-MM-DD') AS d", [offset])).rows[0].d;
    const [yesterday, today, tomorrow] = await Promise.all([day(-1), day(0), day(1)]);
    const save = (values, branch = a.branch1.id) => run(a.admin, async (client) =>
      (await client.query('SELECT app.set_stock_shelf($1, $2::jsonb) AS n', [branch, JSON.stringify([{ productId: item.id, financing: 0, facing: 0, ...values }])])).rows[0].n);
    const level = async (branch = a.branch1.id) => run(a.admin, async (client) =>
      (await client.query('SELECT * FROM app.product_stock_levels($1)', [item.id])).rows.find((line) => line.branch_id === branch));
    const line = async () => row(await list({ basis: 'all' }), item);

    expect(await save({ facing: 6, financing: 20, financingUntil: today })).toBe(1);
    expect(await line()).toMatchObject({ facing: 6, financing: 20, decidedBy: 'financing' });
    // Só a data mudou: grava e entra no histórico.
    expect(await save({ facing: 6, financing: 20, financingUntil: yesterday })).toBe(1);
    expect(await line()).toMatchObject({ facing: 6, financing: 0, decidedBy: 'facing' });
    const saved = await level();
    expect(saved).toMatchObject({ financing: 20, financing_until: yesterday, financing_expired: true, facing_until: null, facing_expired: false, abc_curve: null });
    expect(saved.history[0]).toMatchObject({ reason: 'shelf', fromFinancingUntil: today, toFinancingUntil: yesterday, fromFacingUntil: null });
    // Sem a chave a validade fica (a lista das configurações não manda); igual não grava; nula limpa.
    expect(await save({ facing: 7, financing: 20 })).toBe(1);
    expect((await level()).financing_until).toBe(yesterday);
    expect(await save({ facing: 7, financing: 20, financingUntil: yesterday, facingUntil: null })).toBe(0);
    expect(await save({ facing: 7, financing: 20, financingUntil: null, facingUntil: yesterday })).toBe(1);
    expect(await level()).toMatchObject({ financing_until: null, facing_until: yesterday, facing_expired: true });
    expect(await line()).toMatchObject({ facing: 0, financing: 20 });
    const shelves = await run(a.admin, async (client) =>
      (await client.query('SELECT app.stock_shelf_products($1, $2::jsonb) AS r', [a.branch1.id, JSON.stringify({ filled: true })])).rows[0].r);
    expect(shelves.products.find((found) => found.id === item.id)).toMatchObject({ facing: 7, facingUntil: yesterday, facingExpired: true, financingExpired: false });
    for (const wrong of ['2026-02-30', '24/12/2026', 5, '1999-01-01']) {
      await expect(save({ facingUntil: wrong })).rejects.toSatisfy(hasCode('FA412'));
    }

    // Sobra em outra filial: o financiamento só segura o estoque de lá enquanto vale.
    await receive(item, 30, a.branch2.id);
    await ownerPool.query('INSERT INTO product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum, financing, financing_until) VALUES ($1, $2, $3, 1, 5, 28, $4)',
      [a.group.id, a.branch2.id, item.id, tomorrow]);
    expect((await line()).surplus).toEqual([expect.objectContaining({ branchId: a.branch2.id, quantity: 2 })]);
    await save({ financing: 28, financingUntil: yesterday }, a.branch2.id);
    expect((await line()).surplus).toEqual([expect.objectContaining({ branchId: a.branch2.id, quantity: 25 })]);
  });

  it('opções: só o que tem produto, com o caminho da subcategoria', async () => {
    const result = await options();
    expect(result.categories).toEqual([expect.objectContaining({ id: leaf, products: 2, path: expect.stringMatching(/ › /) })]);
    expect(result.categories[0]).toMatchObject({ name: expect.stringMatching(/^analgésicos$/i), groupName: expect.stringMatching(/^dor$/i), departmentName: expect.stringMatching(/^medicamentos$/i), groupId: expect.any(String), departmentId: expect.any(String) });
    expect(result.commissionGroups).toEqual([expect.objectContaining({ id: commission, products: 1 })]);
    expect(result.pricingGroups.map((g) => g.id)).toEqual([pricing]);
    expect(result.priceFamilies.map((g) => g.id)).toEqual([family]);
    expect(result.manufacturers).toEqual([expect.objectContaining({ products: 2 })]);
    expect(result.suppliers.map((s) => [s.id, s.products])).toEqual([[alfa, 3], [beta, 1]]);
    expect(result.branches.map((x) => x.id)).toEqual(expect.arrayContaining([a.branch1.id, a.branch2.id]));
    // As combinações: cada produto conta uma vez, com as posições nas listas.
    const total = Number((await ownerPool.query('SELECT count(*) FROM product WHERE economic_group_id = $1 AND deleted_at IS NULL AND app.kind_has_stock(kind)', [a.group.id])).rows[0].count);
    expect(result.combos.reduce((sum, combo) => sum + combo[0], 0)).toBe(total);
    expect(result.combos).toContainEqual([1, 0, 0, 0, null, null, [0, 1], [], null]);
    expect(result.combos).toContainEqual([1, 0, 0, null, 0, 0, [0], [], null]);
    // A linha leva a subcategoria e o fabricante para as colunas.
    expect(row(await list(), low)).toMatchObject({ categoryId: leaf, manufacturer: expect.stringMatching(/^laboratório ágil$/i) });
    // A chave do fabricante devolvida serve de filtro.
    expect(ids(await list({ basis: 'all', manufacturers: [result.manufacturers[0].id] }))).toEqual(sorted(low, middle));
  });

  it('permissões: sugestão por filial, vendas só para quem vê vendas', async () => {
    expect((await options(manager)).branches).toEqual([{ id: a.branch1.id, name: a.branch1.name, canOrder: false, canSeeSales: false }]);
    const mine = await list({ basis: 'all' }, manager);
    expect(row(mine, seller).sold).toBeNull();
    expect(row(mine, seller).surplus).toEqual([]);
    await expect(list({ basis: 'sales' }, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(list({ branches: [a.branch1.id, a.branch2.id] }, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(list({ branches: [] })).rejects.toSatisfy(hasCode('FA002'));
    await expect(list({}, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(list({}, b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(options(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    // Outro grupo não vê nada deste.
    expect((await options(b.admin)).suppliers).toEqual([]);
  });
});
