import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setTerminal, setUser, postInvoice } from './helpers.mjs';

// Painel da retaguarda: vendas e compras do período comparadas com o período anterior de mesma
// duração, com os filtros, a partir das views materializadas atualizadas pela rotina.

let a;
let b;
let operator;
let session;
let category;
let productA;
let productB;
let today;
let salesViewer;

const tag = () => randomBytes(4).toString('hex');
let clockMs = Date.now();
function uuidV7() {
  clockMs += 1;
  const bytes = randomBytes(16);
  bytes.writeUIntBE(clockMs, 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}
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

/** Transação confirmada com quem está no contexto (usuário, terminal ou rotina). */
async function committed(setup, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, fn) => committed((c) => setUser(c, user.id), fn);
const asWorker = (fn) => committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dashboard', true)"), fn);
const refresh = () => asWorker((c) => c.query('SELECT app.refresh_dashboard()'));
const dashboard = (user, from, to, filters = {}) =>
  asUser(user, async (c) => (await c.query('SELECT app.dashboard($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);

let sequence = 0;
async function push(entries) {
  return committed((c) => setTerminal(c, a.terminal1.id), async (c) => {
    const items = entries.map(([kind, payload]) => {
      sequence += 1;
      return { id: uuidV7(), sequence, kind, payload };
    });
    return (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(items)])).rows[0].r.results;
  });
}
let saleNumber = 0;
const money = (value) => Math.round(value * 100) / 100;
/** Venda com as contas fechadas. items: [{ product, quantity, price, discount }]; payments: [[método, valor]]. */
function sale(items, payments, soldAt) {
  saleNumber += 1;
  const lines = items.map((item, index) => {
    const gross = money(item.quantity * item.price);
    const discount = item.discount ?? 0;
    return { id: uuidV7(), line: index + 1, product_id: item.product, quantity: item.quantity, unit_price: item.price, discount, total: money(gross - discount) };
  });
  const subtotal = money(lines.reduce((sum, line) => sum + line.quantity * line.unit_price, 0));
  const discountTotal = money(lines.reduce((sum, line) => sum + line.discount, 0));
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, sold_at: soldAt,
    fiscal_model: '65', items: lines, payments: payments.map(([method, amount, change = 0]) => ({ id: uuidV7(), method, amount, change })),
    subtotal, discount_total: discountTotal, total: money(subtotal - discountTotal),
  };
}
const daysAgo = (n) => {
  const date = new Date(`${today}T12:00:00-03:00`);
  date.setUTCDate(date.getUTCDate() - n);
  return date.toISOString();
};
const dateOf = (n) => daysAgo(n).slice(0, 10);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador painel ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, await roleOf('OPERADOR DE CAIXA'), a.branch1.id]);
  // Quem só vê vendas (sem compras): sem a parte de compras nem a margem.
  const { rows: [role] } = await ownerPool.query(`INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só vendas painel') RETURNING *`, [a.group.id]);
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'sales.view'", [role.id]);
  salesViewer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Vê vendas'])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [salesViewer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [salesViewer.id, role.id, a.branch1.id]);

  const level = async (n, parent) => (await ownerPool.query('INSERT INTO product_category (economic_group_id, level, parent_id, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, n, parent, `Nível ${n} ${tag()}`])).rows[0].id;
  category = await level(3, await level(2, await level(1, null)));
  const create = (data) => asUser(a.admin, async (c) => {
    const barcode = gtin();
    const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto painel ${tag()}`, barcode, ...data })])).rows[0].id;
    await c.query('SELECT app.set_product_price($1, NULL, 25, NULL)', [id]);
    return { id, barcode };
  });
  productA = await create({ categoryId: category });
  productB = await create({});
  // Compra lançada hoje: 4 unidades do A a R$ 10 (o custo médio do A fica R$ 10).
  await asUser(a.admin, async (c) => {
    const emitter = branchCnpj(randomRoot(), 1);
    const number = randomInt(1, 999_999_999);
    const xml = '<nfeProc>painel</nfeProc>';
    const id = (await c.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
      protocolNumber: '135260000000001', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
      emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DO PAINEL LTDA', state: 'SP' },
      totals: { products: '40.00', invoice: '40.00' },
      items: [{ number: 1, supplierCode: 'P1', barcode: productA.barcode, description: 'ITEM DO PAINEL', ncm: '30049099', cfop: '6102', unit: 'UN',
                quantity: '4.0000', unitPrice: '10', productsValue: '40.00', batches: [] }],
    }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
    await postInvoice(c, id);
  });
  // Nota do B lançada e estornada: volta para a conferência e não conta como compra.
  await asUser(a.admin, async (c) => {
    const emitter = branchCnpj(randomRoot(), 1);
    const number = randomInt(1, 999_999_999);
    const xml = '<nfeProc>painel estornada</nfeProc>';
    const id = (await c.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
      protocolNumber: '135260000000002', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
      emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA ESTORNADA LTDA', state: 'SP' },
      totals: { products: '10.00', invoice: '10.00' },
      items: [{ number: 1, supplierCode: 'P2', barcode: productB.barcode, description: 'ITEM ESTORNADO', ncm: '30049099', cfop: '6102', unit: 'UN',
                quantity: '2.0000', unitPrice: '5', productsValue: '10.00', batches: [] }],
    }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
    await postInvoice(c, id);
    await c.query("SELECT app.reverse_purchase_invoice($1, 'Lançada por engano')", [id]);
  });
  session = uuidV7();
  expect((await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: daysAgo(10), opening_float: 0 }]]))[0].status).toBe('applied');
  // Hoje: uma venda de A e B em dinheiro (R$ 60) e uma de A com desconto no PIX (R$ 20). Há 8 dias: uma de A (R$ 25) em duas linhas, que ainda é venda de um item só.
  const now = new Date().toISOString();
  const results = await push([
    ['sale', sale([{ product: productA.id, quantity: 2, price: 25 }, { product: productB.id, quantity: 1, price: 10 }], [['cash', 60]], now)],
    ['sale', sale([{ product: productA.id, quantity: 1, price: 25, discount: 5 }], [['pix', 20]], now)],
    // Paga com R$ 50 e leva R$ 25 de troco: no painel, R$ 25 em dinheiro.
    ['sale', sale([{ product: productA.id, quantity: 1, price: 12.5 }, { product: productA.id, quantity: 1, price: 12.5 }], [['cash', 50, 25]], daysAgo(8))],
  ]);
  expect(results.map((r) => r.status)).toEqual(['applied', 'applied', 'applied']);
  // Uma venda de hoje cancelada e uma devolução de hoje (R$ 25 do A).
  const canceled = sale([{ product: productB.id, quantity: 1, price: 10 }], [['cash', 10]], now);
  await push([['sale', canceled]]);
  await ownerPool.query("SELECT app.cancel_sale_effects(s, $2, 'Cliente desistiu da compra') FROM sale s WHERE s.id = $1", [canceled.id, operator.id]);
  const [{ id: itemId, sale_id: saleId }] = (await ownerPool.query('SELECT si.id, si.sale_id FROM sale_item si JOIN sale s ON s.id = si.sale_id WHERE s.economic_group_id = $1 AND si.product_id = $2 AND s.total = 20', [a.group.id, productA.id])).rows;
  const { rows: [ret] } = await ownerPool.query(
    `INSERT INTO sale_return (economic_group_id, branch_id, terminal_id, cash_session_id, sale_id, number, code, operator_id, reason, destination, returned_at, total)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'Troca', 'cash', now(), 20) RETURNING id`,
    [a.group.id, a.branch1.id, a.terminal1.id, session, saleId, 900001, 'D1-900001', operator.id],
  );
  await ownerPool.query('INSERT INTO sale_return_item (economic_group_id, sale_return_id, sale_item_id, quantity, amount) VALUES ($1, $2, $3, 1, 20)',
    [a.group.id, ret.id, itemId]);
});
afterAll(closePools);

describe('painel', () => {
  it('só a rotina atualiza; antes da atualização, o painel não vê as vendas novas', async () => {
    await expect(asUser(a.admin, (c) => c.query('SELECT app.refresh_dashboard()'))).rejects.toSatisfy(hasCode('FA002'));
    const before = await dashboard(a.admin, dateOf(6), today);
    const at = (await asWorker((c) => c.query('SELECT app.refresh_dashboard() AS at'))).rows?.[0]?.at;
    expect(at ?? true).toBeTruthy();
    const after = await dashboard(a.admin, dateOf(6), today);
    expect(after.cards.revenue.current).toBeGreaterThan(before.cards.revenue.current);
    expect(new Date(after.refreshed_at).getTime()).toBeGreaterThan(Date.now() - 60_000);
  });

  it('cards do período e do anterior: faturamento, vendas, ticket, itens, desconto, margem, compras, devoluções e cancelamentos', async () => {
    await refresh();
    const d = await dashboard(a.admin, dateOf(6), today);
    expect(d.period).toEqual({ from: dateOf(6), to: today });
    expect(d.previous).toEqual({ from: dateOf(13), to: dateOf(7) });
    expect(d).toMatchObject({ can_sales: true, can_purchases: true, can_cost: true });
    expect(d.cards).toMatchObject({
      revenue: { current: 80, previous: 25 },
      sales: { current: 2, previous: 1 },
      avg_ticket: { current: 40, previous: 25 },
      items_per_sale: { current: 2, previous: 2 },
      discount_pct: { current: 5.88, previous: 0 },
      // Margem só onde há custo (o A, a R$ 10): R$ 70 de venda contra R$ 30 de custo.
      // A venda de 8 dias atrás foi antes da compra: sem custo na hora, fica fora da margem.
      margin: { current: 40, previous: 0, current_pct: 57.14, previous_pct: null, coverage_pct: 87.5 },
      purchases: { current: 40, previous: 0 },
      invoices: { current: 1, previous: 0 },
      returns: { current: 20, previous: 0 },
      canceled: { current: 1, previous: 0, current_value: 10, previous_value: 0 },
    });
    expect(d.daily).toHaveLength(7);
    expect(d.daily.at(-1)).toMatchObject({ day: today, previous_day: dateOf(7), revenue: 80, purchases: 40 });
    expect(d.daily[5]).toMatchObject({ day: dateOf(1), previous_day: dateOf(8), revenue: 0, previous_revenue: 25 });
    expect(d.tables.products.map((r) => [r.key, r.current, r.previous, r.quantity])).toEqual([[productA.id, 70, 25, 3], [productB.id, 10, 0, 1]]);
    expect(d.tables.payments).toEqual([{ key: 'cash', label: 'cash', current: 60, previous: 25 }, { key: 'pix', label: 'pix', current: 20, previous: 0 }]);
    expect(d.tables.categories.find((r) => r.key === category)).toMatchObject({ current: 70, previous: 25 });
    expect(d.tables.sellers).toEqual([expect.objectContaining({ key: operator.id, current: 80, previous: 25, sales: 2 })]);
    // O A deu lucro e o B não tem custo: ninguém abaixo do custo.
    expect(d.negative_margin).toEqual({ count: 0, margin: 0, rows: [] });
    expect(d.tables.suppliers).toEqual([expect.objectContaining({ label: 'DISTRIBUIDORA DO PAINEL LTDA', current: 40, previous: 0 })]);
    expect(d.tables.branches.find((r) => r.key === a.branch1.id)).toMatchObject({ current: 80, previous: 25, purchases: 40 });
  });

  it('os filtros valem para tudo: produto, categoria, forma de pagamento, vendedor, fornecedor e filial', async () => {
    await refresh();
    const range = [dateOf(6), today];
    const byProduct = await dashboard(a.admin, ...range, { product: productB.id });
    expect(byProduct.cards).toMatchObject({ revenue: { current: 10 }, sales: { current: 1 }, purchases: { current: 0 }, returns: { current: 0 }, canceled: { current: 1 } });
    expect(byProduct.tables.payments).toEqual([{ key: 'cash', label: 'cash', current: 60, previous: 0 }]);
    const byCategory = await dashboard(a.admin, ...range, { category });
    expect(byCategory.cards).toMatchObject({ revenue: { current: 70, previous: 25 }, purchases: { current: 40 }, returns: { current: 20 } });
    const byMethod = await dashboard(a.admin, ...range, { method: 'pix' });
    expect(byMethod.cards).toMatchObject({ revenue: { current: 20, previous: 0 }, sales: { current: 1 } });
    const bySeller = await dashboard(a.admin, ...range, { seller: a.admin.id });
    expect(bySeller.cards).toMatchObject({ revenue: { current: 0 }, purchases: { current: 40 } });
    const supplier = (await dashboard(a.admin, ...range)).tables.suppliers[0].key;
    expect((await dashboard(a.admin, ...range, { supplier })).cards).toMatchObject({ purchases: { current: 40 }, revenue: { current: 80 } });
    expect((await dashboard(a.admin, ...range, { supplier: a.admin.id })).cards.purchases.current).toBe(0);
    const otherBranch = await dashboard(a.admin, ...range, { branch: a.branch2.id });
    expect(otherBranch.cards).toMatchObject({ revenue: { current: 0 }, purchases: { current: 0 } });
    const manufacturer = (await dashboard(a.admin, ...range)).tables.manufacturers[0].key;
    expect((await dashboard(a.admin, ...range, { manufacturer })).cards.revenue.current).toBe(80);
  });

  it('quem só vê vendas não vê compras nem margem; outro grupo não vê nada; período e filtros inválidos', async () => {
    await refresh();
    const sales = await dashboard(salesViewer, dateOf(6), today);
    expect(sales).toMatchObject({ can_sales: true, can_purchases: false, can_cost: false, cards: { revenue: { current: 80 }, margin: null, purchases: { current: 0 } } });
    expect(sales.tables.suppliers).toEqual([]);
    expect(sales.negative_margin).toBeNull();
    const { rows: [buyerRole] } = await ownerPool.query(`INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só compras painel') RETURNING *`, [a.group.id]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'purchases.view'", [buyerRole.id]);
    const buyer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Vê compras painel'])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [buyer.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [buyer.id, buyerRole.id, a.branch1.id]);
    expect(await dashboard(buyer, dateOf(6), today)).toMatchObject({
      can_sales: false, can_purchases: true, can_cost: false, cards: { revenue: { current: 0 }, purchases: { current: 40 }, margin: null },
    });
    const other = await dashboard(b.admin, dateOf(6), today);
    expect(other.cards).toMatchObject({ revenue: { current: 0 }, purchases: { current: 0 } });
    expect(other.tables.products).toEqual([]);
    const nobody = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Sem nada'])).rows[0];
    await expect(dashboard(nobody, dateOf(6), today)).rejects.toSatisfy(hasCode('FA002'));
    await expect(dashboard(a.admin, today, dateOf(1))).rejects.toSatisfy(hasCode('FA620'));
    await expect(dashboard(a.admin, dateOf(400), today)).rejects.toSatisfy(hasCode('FA620'));
    await expect(dashboard(a.admin, dateOf(6), today, { product: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    // As views materializadas não abrem para o app.
    await expect(asUser(a.admin, (c) => c.query('SELECT count(*) FROM mv_dash_sale_line'))).rejects.toThrow();
  });

  it('vendas de um item só: card, números do vendedor para o ranking, filtro e a lista do vendedor', async () => {
    await refresh();
    const range = [dateOf(6), today];
    // Hoje: uma venda com A e B (dois produtos) e uma só com A; há 8 dias, uma só com A.
    const d = await dashboard(a.admin, ...range);
    expect(d.single).toBe(false);
    expect(d.cards.single_item).toEqual({ current: 1, previous: 1, current_pct: 50, previous_pct: 100 });
    expect(d.single_sales).toBeNull();
    expect(d.tables.sellers[0]).toMatchObject({
      key: operator.id, current: 80, previous: 25, sales: 2, previous_sales: 1, avg_ticket: 40, previous_avg_ticket: 25,
      items_per_sale: 2, previous_items_per_sale: 2, single: 1, previous_single: 1, single_pct: 50, previous_single_pct: 100,
    });
    // Só as vendas de um item: o painel inteiro passa a mostrar só elas.
    const single = await dashboard(a.admin, ...range, { single: true });
    expect(single.single).toBe(true);
    expect(single.cards).toMatchObject({
      revenue: { current: 20, previous: 25 }, sales: { current: 1, previous: 1 }, single_item: { current: 1, current_pct: 100 },
      canceled: { current: 1 },
    });
    expect(single.tables.products.map((r) => r.key)).toEqual([productA.id]);
    expect(single.tables.payments).toEqual([
      { key: 'pix', label: 'pix', current: 20, previous: 0 }, { key: 'cash', label: 'cash', current: 0, previous: 25 },
    ]);
    expect(single.single_sales).toEqual([expect.objectContaining({ product: expect.any(String), quantity: 1, total: 20, code: expect.stringMatching(/^1-\d{6}$/) })]);
    // O vendedor escolhido: a lista das vendas de um item dele.
    const bySeller = await dashboard(a.admin, ...range, { seller: operator.id });
    expect(bySeller.single_sales).toHaveLength(1);
    expect(bySeller.single_sales[0]).toMatchObject({ seller: operator.name, total: 20 });
    expect((await dashboard(a.admin, ...range, { seller: a.admin.id })).single_sales).toEqual([]);
    await expect(dashboard(a.admin, ...range, { single: 'talvez' })).rejects.toSatisfy(hasCode('FA005'));
  });
});

describe('painel: estoque', () => {
  const stockOf = (user, from, to, filters = {}) =>
    asUser(user, async (c) => (await c.query('SELECT app.dashboard_stock($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);
  let stopped;
  let expiring;
  let zeroed;
  let seventy;
  let forty;
  let stockViewer;

  beforeAll(async () => {
    const create = (name) => asUser(a.admin, async (c) => {
      const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode: gtin() })])).rows[0].id;
      await c.query('SELECT app.set_product_price($1, NULL, 25, NULL)', [id]);
      return id;
    });
    stopped = await create('Parado');
    expiring = await create('Vencendo');
    const move = (product, quantity, batch = null) => ownerPool.query(
      "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason) VALUES ($1, $2, $3, $4, 'adjustment', $5, 'teste do painel')",
      [a.group.id, a.branch1.id, product, batch, quantity],
    );
    // A (custo R$ 10) volta a ter saldo: 10 a mais; o parado nunca vendeu; o lote vence em 20 dias.
    await move(productA.id, 10);
    await move(stopped, 5);
    await ownerPool.query('UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2', [expiring, a.branch1.id]);
    const { rows: [batch] } = await ownerPool.query(
      "INSERT INTO product_batch (economic_group_id, branch_id, product_id, batch_number, expires_on) VALUES ($1, $2, $3, 'L-PAINEL', ($4::date + 20)) RETURNING id",
      [a.group.id, a.branch1.id, expiring, today],
    );
    await move(expiring, 3, batch.id);
    // Lote que já saiu todo: não aparece entre os vencendo.
    const { rows: [gone] } = await ownerPool.query(
      "INSERT INTO product_batch (economic_group_id, branch_id, product_id, batch_number, expires_on) VALUES ($1, $2, $3, 'L-ZERADO', ($4::date + 10)) RETURNING id",
      [a.group.id, a.branch1.id, expiring, today],
    );
    await move(expiring, 2, gone.id);
    await move(expiring, -2, gone.id);
    // Custo mais novo do A (R$ 12) e custo do parado (R$ 2), presos ao item da compra do A.
    const { rows: [purchase] } = await ownerPool.query(
      'SELECT purchase_invoice_item_id AS item FROM product_cost WHERE product_id = $1 AND branch_id = $2 LIMIT 1', [productA.id, a.branch1.id],
    );
    for (const [product, cost] of [[productA.id, 12], [stopped, 2], [productB.id, 3]]) {
      await ownerPool.query(
        'INSERT INTO product_cost (economic_group_id, branch_id, product_id, average_cost, stock_before, entry_quantity, entry_cost, purchase_invoice_item_id) VALUES ($1, $2, $3, $4, 0, 1, $4, $5)',
        [a.group.id, a.branch1.id, product, cost, purchase.item],
      );
    }
    // Vendas antigas, num caixa aberto há 80 dias: o de 70 dias tem saldo (faixa de 60 a 89 dias, ainda não
    // parado); o de 40 dias ficou sem saldo, mas não vendeu nos últimos 30: não é ruptura.
    seventy = await create('Setenta');
    forty = await create('Quarenta');
    await move(seventy, 3);
    await move(forty, 1);
    const oldSession = uuidV7();
    expect((await push([['cash_session_open', { id: oldSession, operator_id: operator.id, opened_at: daysAgo(80), opening_float: 0 }]]))[0].status).toBe('applied');
    const old = (product, days) => ({ ...sale([{ product, quantity: 1, price: 25 }], [['cash', 25]], daysAgo(days)), cash_session_id: oldSession });
    expect((await push([['sale', old(seventy, 70)], ['sale', old(forty, 40)]])).map((r) => r.status)).toEqual(['applied', 'applied']);
    // Zerado sem venda: não é ruptura. O B na filial 2 nunca vendeu lá: parado na filial 2.
    zeroed = await create('Zerado');
    await move(zeroed, 1);
    await move(zeroed, -1);
    await ownerPool.query(
      "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason) VALUES ($1, $2, $3, 'adjustment', 2, 'teste do painel')",
      [a.group.id, a.branch2.id, productB.id],
    );
    // Quem só vê o estoque: sem o custo.
    const { rows: [role] } = await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só estoque painel') RETURNING *", [a.group.id]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'stock.view'", [role.id]);
    stockViewer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Vê estoque'])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [stockViewer.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [stockViewer.id, role.id, a.branch1.id]);
    await refresh();
  });

  it('cards de agora: valor a custo e a preço, produtos com saldo, ruptura, parado, cobertura, giro e lotes vencendo', async () => {
    const s = await stockOf(a.admin, dateOf(6), today);
    expect(s.period).toEqual({ from: dateOf(6), to: today, stock_day: today });
    expect(s.can_cost).toBe(true);
    expect(new Date(s.refreshed_at).getTime()).toBeGreaterThan(Date.now() - 60_000);
    // Filial 1 — A: 4 comprados + 10 − 5 vendidos = 9 (R$ 108 a custo, R$ 225 a preço); parado: 5 (R$ 10, R$ 125);
    // lote: 3 (R$ 75); B: −1 (fora do valor). Filial 2 — B: 2 (sem custo lá, R$ 50).
    expect(s.cards.cost_value.current).toBe(118);
    expect(s.cards.products_with_stock.current).toBe(5);
    // B ficou sem saldo e vendeu hoje: ruptura.
    expect(s.cards.rupture.current).toBe(1);
    expect(s.cards.stopped).toMatchObject({ current: 3, current_value: 10 });
    // R$ 525 de estoque (com os 2 do Setenta) ÷ (R$ 80 em 7 dias): 45,9 dias. Giro: R$ 30 de custo vendido ÷ R$ 118.
    expect(s.cards.price_value.current).toBe(525);
    expect(s.cards.coverage_days.current).toBe(45.9);
    expect(s.cards.turnover.current).toBe(0.25);
    expect(s.cards.expiring).toMatchObject({ expired: 0, d30: 1, d60: 0, d90: 0, value: 0 });
    // Sem foto do dia anterior ao período: a comparação vem vazia.
    expect(s.cards.price_value.previous).toBeNull();
    expect(s.tables.rupture.map((r) => [r.product_id, r.sold_30d, r.branch_name])).toEqual([[productB.id, 1, a.branch1.name]]);
    expect(s.tables.stopped.map((r) => [r.product_id, r.band, r.last_sale_day])).toEqual(expect.arrayContaining([[stopped, 180, null], [expiring, 180, null]]));
    expect(s.tables.stopped_bands).toEqual({ d30: 0, d60: 1, d90: 0, d180: 3 });
    expect(s.tables.stopped.find((r) => r.product_id === seventy)).toMatchObject({ band: 60, days: 70, last_sale_day: dateOf(70) });
    expect(s.tables.rupture.some((r) => r.product_id === forty)).toBe(false);
    expect(s.tables.expiring).toEqual([expect.objectContaining({ product_id: expiring, batch_number: 'L-PAINEL', days_left: 20, quantity: 3 })]);
    expect(s.tables.branches).toEqual([{ key: a.branch1.id, label: a.branch1.name, current: 118, previous: null }]);
    expect(s.tables.stopped.find((r) => r.product_id === stopped)).toMatchObject({ cost_value: 10, price_value: 125 });
    // O zerado não vendeu: fora da ruptura; o B na filial 2 tem saldo e nunca vendeu lá.
    expect(s.tables.rupture.some((r) => r.product_id === zeroed)).toBe(false);
    const second = await stockOf(a.admin, dateOf(6), today, { branch: a.branch2.id });
    expect(second.tables.stopped.map((r) => [r.product_id, r.last_sale_day])).toEqual([[productB.id, null]]);
    expect(second.cards.products_with_stock.current).toBe(1);
  });

  it('a foto do dia guarda o estoque por filial, categoria e fabricante e é refeita a cada atualização', async () => {
    const rows = async () => (await ownerPool.query(
      'SELECT category_id, cost_value::float, price_value::float, products_with_stock, rupture, stopped FROM dashboard_stock_day WHERE branch_id = $1 AND day = $2::date ORDER BY price_value DESC',
      [a.branch1.id, today],
    )).rows;
    const first = await rows();
    expect(first.reduce((sum, r) => sum + r.price_value, 0)).toBe(475);
    expect(first.find((r) => r.category_id === category)).toMatchObject({ cost_value: 108, price_value: 225, products_with_stock: 1, rupture: 0, stopped: 0 });
    expect(first.reduce((sum, r) => sum + r.products_with_stock, 0)).toBe(4);
    expect(first.reduce((sum, r) => sum + r.rupture, 0)).toBe(1);
    expect(first.reduce((sum, r) => sum + r.stopped, 0)).toBe(2);
    const adjust = (quantity) => ownerPool.query(
      "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason) VALUES ($1, $2, $3, 'adjustment', $4, 'teste')",
      [a.group.id, a.branch1.id, productA.id, quantity],
    );
    await adjust(1);
    await refresh();
    const second = await rows();
    expect(second).toHaveLength(first.length);
    expect(second.find((r) => r.category_id === category)).toMatchObject({ cost_value: 120, price_value: 250 });
    await adjust(-1);
    await refresh();
  });

  it('compara com a foto do fim do período anterior; período no passado usa a foto do último dia', async () => {
    await ownerPool.query(
      `INSERT INTO dashboard_stock_day (economic_group_id, branch_id, day, category_id, cost_value, price_value, products_with_stock, rupture, stopped, stopped_value)
       VALUES ($1, $2, $3::date, $4, 60, 150, 1, 2, 0, 0)`,
      [a.group.id, a.branch1.id, dateOf(7), category],
    );
    // Outra linha da foto, sem categoria: entra no total, não no filtro da categoria.
    await ownerPool.query(
      `INSERT INTO dashboard_stock_day (economic_group_id, branch_id, day, category_id, manufacturer_key, cost_value, price_value, products_with_stock, rupture, stopped, stopped_value)
       VALUES ($1, $2, $3::date, NULL, 'o:outro', 40, 100, 2, 0, 1, 4)`,
      [a.group.id, a.branch1.id, dateOf(7)],
    );
    const s = await stockOf(a.admin, dateOf(6), today);
    expect(s.cards).toMatchObject({
      cost_value: { current: 118, previous: 100 }, price_value: { current: 525, previous: 250 },
      products_with_stock: { previous: 3 }, rupture: { previous: 2 }, stopped: { previous: 1, previous_value: 4 },
    });
    // 250 ÷ (R$ 25 em 7 dias) = 70 dias; giro do anterior: sem custo vendido.
    expect(s.cards.coverage_days.previous).toBe(70);
    expect(s.cards.turnover.previous).toBe(0);
    expect(s.tables.categories.find((r) => r.key === category)).toMatchObject({ current: 108, previous: 60 });
    // Período que terminou há 7 dias: o estoque é a foto daquele dia.
    const past = await stockOf(a.admin, dateOf(13), dateOf(7));
    expect(past.period.stock_day).toBe(dateOf(7));
    expect(past.cards.price_value.current).toBe(250);
    // Filtro de produto: sem foto (comparação vazia), estoque de agora só dele.
    const one = await stockOf(a.admin, dateOf(6), today, { product: productA.id });
    expect(one.cards).toMatchObject({ price_value: { current: 225, previous: null }, products_with_stock: { current: 1 } });
    const cat = await stockOf(a.admin, dateOf(6), today, { category });
    expect(cat.cards.price_value).toEqual({ current: 225, previous: 150 });
  });

  it('quem só vê o estoque não vê o custo; sem estoque não abre; período e filtros inválidos', async () => {
    const s = await stockOf(stockViewer, dateOf(6), today);
    expect(s.can_cost).toBe(false);
    expect(s.cards.cost_value).toBeNull();
    expect(s.cards.turnover).toBeNull();
    expect(s.cards.stopped.current_value).toBeNull();
    expect(s.cards.expiring.value).toBeNull();
    expect(s.tables.stopped.every((r) => r.cost_value === null)).toBe(true);
    expect(s.tables.stopped.find((r) => r.product_id === stopped)).toMatchObject({ cost_value: null, price_value: 125 });
    // Sem custo, as tabelas de valor usam o preço de venda.
    expect(s.tables.branches.map((r) => r.current)).toEqual([475]);
    await expect(stockOf(salesViewer, dateOf(6), today)).rejects.toSatisfy(hasCode('FA002'));
    await expect(stockOf(b.admin, dateOf(6), today, { branch: a.branch1.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(stockOf(a.admin, today, dateOf(1))).rejects.toSatisfy(hasCode('FA620'));
    await expect(stockOf(a.admin, dateOf(400), today)).rejects.toSatisfy(hasCode('FA620'));
    await expect(stockOf(a.admin, dateOf(6), today, { category: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    // O app não lê a foto direto.
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM dashboard_stock_day')).rows[0].n)).toBe(0);
  });
});

describe('painel: clientes', () => {
  const customersOf = (user, from, to, filters = {}) =>
    asUser(user, async (c) => (await c.query('SELECT app.dashboard_customers($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);
  const cpf = () => {
    const base = Array.from({ length: 9 }, () => randomInt(10));
    if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
    const digit = (digits) => {
      const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
      return rest === 10 ? 0 : rest;
    };
    const first = digit(base);
    return [...base, first, digit([...base, first])].join('');
  };
  let fresh;
  let back;
  let gone;
  let ancient;

  beforeAll(async () => {
    const customer = async (name) => (await ownerPool.query(
      "INSERT INTO customer (economic_group_id, person_type, document, name, phone) VALUES ($1, 'individual', $2, $3, '11999990000') RETURNING id",
      [a.group.id, cpf(), `${name} ${tag()}`],
    )).rows[0].id;
    fresh = await customer('Nova');
    back = await customer('Voltou');
    gone = await customer('Sumiu');
    ancient = await customer('Antiga');
    const oldSession = uuidV7();
    expect((await push([['cash_session_open', { id: oldSession, operator_id: operator.id, opened_at: daysAgo(150), opening_float: 0 }]]))[0].status).toBe('applied');
    const sold = (customerId, total, days) => ({
      ...sale([{ product: productA.id, quantity: 1, price: total }], [['cash', total]], days === 0 ? new Date().toISOString() : daysAgo(days)),
      cash_session_id: days === 0 ? session : oldSession,
      customer_id: customerId,
    });
    const results = await push([
      ['sale', sold(fresh, 30, 0)],
      ['sale', sold(fresh, 10, 0)],
      ['sale', sold(back, 20, 30)],
      ['sale', sold(back, 40, 0)],
      ['sale', sold(gone, 50, 30)],
      ['sale', sold(ancient, 15, 120)],
    ]);
    expect(results.map((r) => r.status)).toEqual(['applied', 'applied', 'applied', 'applied', 'applied', 'applied']);
    await ownerPool.query(
      "INSERT INTO customer_abc (economic_group_id, branch_id, customer_id, curve, sales_count, calculated_at) VALUES ($1, $2, $3, 'A', 1, now())",
      [a.group.id, a.branch1.id, fresh],
    );
    // Curva de outra filial não conta para a compra feita na filial 1.
    await ownerPool.query(
      "INSERT INTO customer_abc (economic_group_id, branch_id, customer_id, curve, sales_count, calculated_at) VALUES ($1, $2, $3, 'B', 1, now())",
      [a.group.id, a.branch2.id, back],
    );
    await refresh();
  });

  it('identificadas, ativos, novos, recorrentes, sumidos, ticket e curva ABC, com o período anterior', async () => {
    const d = await customersOf(a.admin, dateOf(6), today);
    expect(d.period).toEqual({ from: dateOf(6), to: today });
    expect(new Date(d.refreshed_at).getTime()).toBeGreaterThan(Date.now() - 120_000);
    // Período: 2 vendas sem cliente (R$ 60 e R$ 20) e 3 com cliente (R$ 30 e R$ 10 da nova, R$ 40 da que voltou).
    expect(d.cards).toMatchObject({
      identified_pct: { current: 60, previous: 0 },
      active: { current: 2, previous: 0 },
      new: { current: 1, previous: 0 },
      returning: { current: 1, previous: 0 },
      lost: { current: 1 },
      identified_ticket: { current: 26.67, previous: null },
      anonymous_ticket: { current: 40, previous: 25 },
      purchases_per_customer: { current: 1.5, previous: null },
    });
    expect(d.curves).toEqual([{ curve: 'A', customers: 1, revenue: 40 }]);
    const top = d.tables.top.map((r) => [r.customer_id, r.sales, r.revenue, r.avg_ticket, r.previous, r.last_day]);
    expect(top).toHaveLength(2);
    expect(top).toEqual(expect.arrayContaining([[back, 1, 40, 40, 0, today], [fresh, 2, 40, 20, 0, today]]));
    expect(d.tables.top[0].document).toMatch(/^\d{3}\.\*{3}\.\*{3}-\d{2}$/);
    // A sumida comprou há 30 dias; a antiga, há 120 (fora dos 90 dias): não conta.
    expect(d.tables.lost).toEqual([expect.objectContaining({ customer_id: gone, before_revenue: 50, before_sales: 1, last_day: dateOf(30), days: 30 })]);
    expect(d.tables.lost.some((r) => r.customer_id === ancient)).toBe(false);
  });

  it('período de 30 dias atrás: a que voltou era nova e a antiga já tinha sumido', async () => {
    const d = await customersOf(a.admin, dateOf(30), dateOf(30));
    expect(d.cards).toMatchObject({ active: { current: 2 }, new: { current: 2 }, returning: { current: 0 } });
    // As duas compraram pela primeira vez neste dia (a que voltou só voltou depois).
    expect(d.tables.top.map((r) => r.customer_id).sort()).toEqual([back, gone].sort());
  });

  it('filtro de vendedor e de filial; quem não vê clientes não abre; período inválido', async () => {
    const none = await customersOf(a.admin, dateOf(6), today, { seller: b.admin.id });
    expect(none.cards).toMatchObject({ active: { current: 0 }, identified_pct: { current: null } });
    expect((await customersOf(a.admin, dateOf(6), today, { seller: operator.id })).cards.active.current).toBe(2);
    expect((await customersOf(a.admin, dateOf(6), today, { branch: a.branch2.id })).cards.active.current).toBe(0);
    await expect(customersOf(salesViewer, dateOf(6), today)).rejects.toSatisfy(hasCode('FA002'));
    await expect(customersOf(b.admin, dateOf(6), today, { branch: a.branch1.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(customersOf(a.admin, today, dateOf(1))).rejects.toSatisfy(hasCode('FA620'));
    await expect(customersOf(a.admin, dateOf(400), today)).rejects.toSatisfy(hasCode('FA620'));
    await expect(customersOf(a.admin, dateOf(6), today, { seller: 'x' })).rejects.toSatisfy(hasCode('FA005'));
  });
});

describe('painel: metas e horários', () => {
  const month = () => `${today.slice(0, 8)}01`;
  const goalsOf = (user, m, filters = {}) =>
    asUser(user, async (c) => (await c.query('SELECT app.dashboard_goals($1::date, $2::jsonb) AS x', [m, JSON.stringify(filters)])).rows[0].x);
  const hoursOf = (user, from, to, filters = {}) =>
    asUser(user, async (c) => (await c.query('SELECT app.dashboard_hours($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);
  const setGoal = (user, branch, m, seller, amount) =>
    asUser(user, async (c) => (await c.query('SELECT app.set_sales_goal($1, $2::date, $3, $4) AS id', [branch, m, seller, amount])).rows[0].id);
  const monthSales = async (seller = null) => Number((await ownerPool.query(
    `SELECT COALESCE(sum(total), 0) AS s FROM sale WHERE branch_id = $1 AND deleted_at IS NULL AND canceled_at IS NULL
        AND (sold_at AT TIME ZONE 'America/Sao_Paulo')::date >= $2::date AND ($3::uuid IS NULL OR COALESCE(seller_id, sold_by) = $3)`,
    [a.branch1.id, month(), seller],
  )).rows[0].s);

  beforeAll(async () => {
    await refresh();
  });

  it('lança, muda e tira a meta da filial e do vendedor; o painel mostra atingido, %, projeção e quanto falta por dia', async () => {
    const m = month();
    const id = await setGoal(a.admin, a.branch1.id, `${today.slice(0, 8)}15`, null, 1000);
    expect(await setGoal(a.admin, a.branch1.id, m, null, 2000)).toBe(id);
    await setGoal(a.admin, a.branch1.id, m, operator.id, 500);
    // Meta de outro vendedor (sem vendas): fica fora quando o filtro é o operador.
    await setGoal(a.admin, a.branch1.id, m, a.admin.id, 300);
    const row = (await ownerPool.query('SELECT month::text, amount, created_by, seller_id FROM sales_goal WHERE id = $1', [id])).rows[0];
    expect(row).toEqual({ month: m, amount: '2000.00', created_by: a.admin.id, seller_id: null });

    const g = await goalsOf(a.admin, m, { branch: a.branch1.id });
    const days = Number((await ownerPool.query("SELECT EXTRACT(DAY FROM (date_trunc('month', $1::date) + interval '1 month - 1 day'))::int AS d", [m])).rows[0].d);
    const elapsed = Number(today.slice(8, 10));
    const achieved = await monthSales();
    expect(g).toMatchObject({ month: m, days, elapsed, today });
    expect(g.total.goal).toBe(2000);
    expect(g.total.achieved).toBe(achieved);
    expect(g.total.pct).toBe(Math.round((10000 * achieved) / 2000) / 100);
    expect(g.total.projection).toBe(Math.round((100 * achieved * days) / elapsed) / 100);
    if (days > elapsed) expect(g.total.per_day_left).toBe(Math.max(0, Math.round((100 * (2000 - achieved)) / (days - elapsed)) / 100));
    expect(g.branches).toEqual([expect.objectContaining({ branch_id: a.branch1.id, goal: 2000, achieved, can_manage: true })]);
    const seller = g.sellers.find((r) => r.seller_id === operator.id);
    expect(seller).toMatchObject({ goal: 500, achieved: await monthSales(operator.id), name: operator.name, branch_name: a.branch1.name });
    // Filtro do vendedor: sem a meta da filial no total.
    const one = await goalsOf(a.admin, m, { branch: a.branch1.id, seller: operator.id });
    expect(one.total).toMatchObject({ goal: null, pct: null, achieved: await monthSales(operator.id) });
    expect(one.sellers.map((r) => r.seller_id)).toEqual([operator.id]);
    // Vendedor sem vendas: nada atingido.
    expect((await goalsOf(a.admin, m, { branch: a.branch1.id, seller: salesViewer.id })).total.achieved).toBe(0);
    expect((await goalsOf(a.admin, m, { branch: a.branch1.id })).sellers.find((r) => r.seller_id === a.admin.id)).toMatchObject({ goal: 300, achieved: 0 });

    // Tirar a meta (valor vazio) é exclusão lógica.
    expect(await setGoal(a.admin, a.branch1.id, m, operator.id, null)).toBeNull();
    const gone = (await ownerPool.query('SELECT deleted_at FROM sales_goal WHERE branch_id = $1 AND seller_id = $2', [a.branch1.id, operator.id])).rows;
    expect(gone).toHaveLength(1);
    expect(gone[0].deleted_at).not.toBeNull();
    expect((await goalsOf(a.admin, m, { branch: a.branch1.id })).sellers.find((r) => r.seller_id === operator.id)).toMatchObject({ goal: null });

    // Mês que vem: nada corrido, sem projeção; mês passado: todos os dias corridos.
    const next = (await ownerPool.query("SELECT (date_trunc('month', $1::date) + interval '1 month')::date::text AS d", [m])).rows[0].d;
    expect((await goalsOf(a.admin, next, { branch: a.branch1.id }))).toMatchObject({ elapsed: 0, total: { projection: null, achieved: 0 } });
    const last = (await ownerPool.query("SELECT (date_trunc('month', $1::date) - interval '1 month')::date::text AS d", [m])).rows[0].d;
    const past = await goalsOf(a.admin, last, { branch: a.branch1.id });
    expect(past.elapsed).toBe(past.days);
    // Só as vendas daquele mês.
    const lastSales = Number((await ownerPool.query(
      `SELECT COALESCE(sum(total), 0) AS s FROM sale WHERE branch_id = $1 AND deleted_at IS NULL AND canceled_at IS NULL
          AND date_trunc('month', sold_at AT TIME ZONE 'America/Sao_Paulo')::date = $2::date`, [a.branch1.id, last],
    )).rows[0].s);
    expect(past.total.achieved).toBe(lastSales);
    expect(past.total.per_day_left).toBeNull();
  });

  it('meta inválida, sem permissão, de outro grupo ou de vendedor de fora; o operador não lança', async () => {
    const m = month();
    for (const [mm, amount] of [[m, 0], [m, -1], [m, 10.001], ['2019-12-01', 10], [`${Number(today.slice(0, 4)) + 3}-01-01`, 10], [null, 10]]) {
      await expect(setGoal(a.admin, a.branch1.id, mm, null, amount)).rejects.toSatisfy(hasCode('FA661'));
    }
    await expect(setGoal(a.admin, a.branch1.id, m, b.admin.id, 10)).rejects.toSatisfy(hasCode('FA006'));
    await expect(setGoal(b.admin, a.branch1.id, m, null, 10)).rejects.toSatisfy(hasCode('FA006'));
    await expect(setGoal(operator, a.branch1.id, m, null, 10)).rejects.toSatisfy(hasCode('FA002'));
    await expect(goalsOf(a.oneBranchUser, m)).rejects.toSatisfy(hasCode('FA002'));
    await expect(goalsOf(a.admin, null)).rejects.toSatisfy(hasCode('FA620'));
    await expect(goalsOf(a.admin, m, { seller: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    // Quem só vê vendas vê as metas, sem poder lançar.
    const g = await goalsOf(salesViewer, m);
    expect(g.branches.every((r) => r.can_manage === false)).toBe(true);
    await expect(setGoal(salesViewer, a.branch1.id, m, null, 10)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('mapa de horários: faturamento e vendas por dia da semana e hora, e quantos dias de cada', async () => {
    const h = await hoursOf(a.admin, dateOf(6), today);
    const expected = (await ownerPool.query(
      `SELECT EXTRACT(ISODOW FROM sold_at AT TIME ZONE 'America/Sao_Paulo')::int AS weekday, EXTRACT(HOUR FROM sold_at AT TIME ZONE 'America/Sao_Paulo')::int AS hour,
              sum(total)::float AS revenue, count(*)::int AS sales
         FROM sale WHERE economic_group_id = $1 AND deleted_at IS NULL AND canceled_at IS NULL
          AND (sold_at AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN $2::date AND $3::date
        GROUP BY 1, 2 ORDER BY 1, 2`,
      [a.group.id, dateOf(6), today],
    )).rows;
    expect(h.cells).toEqual(expected);
    expect(Object.values(h.weekdays).reduce((sum, n) => sum + n, 0)).toBe(7);
    expect(Object.keys(h.weekdays).sort()).toEqual(['1', '2', '3', '4', '5', '6', '7']);
    expect((await hoursOf(a.admin, dateOf(6), today, { seller: b.admin.id })).cells).toEqual([]);
    expect((await hoursOf(a.admin, dateOf(6), today, { branch: a.branch2.id })).cells).toEqual([]);
    await expect(hoursOf(a.oneBranchUser, dateOf(6), today)).rejects.toSatisfy(hasCode('FA002'));
    await expect(hoursOf(a.admin, today, dateOf(1))).rejects.toSatisfy(hasCode('FA620'));
    await expect(hoursOf(a.admin, dateOf(400), today)).rejects.toSatisfy(hasCode('FA620'));
  });

  it('regras da tabela das metas', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const insert = (m, amount) => client.query(
        'INSERT INTO sales_goal (economic_group_id, branch_id, month, amount) VALUES ($1, $2, $3::date, $4) RETURNING id', [a.group.id, a.branch2.id, m, amount],
      );
      for (const [m, amount, constraint] of [['2026-11-02', 10, 'sales_goal_month_check'], ['2026-11-01', 0, 'sales_goal_amount_check']]) {
        await client.query('SAVEPOINT s');
        await expect(insert(m, amount)).rejects.toMatchObject({ constraint });
        await client.query('ROLLBACK TO s');
      }
      const { rows: [row] } = await insert('2026-11-01', 10);
      await client.query('SAVEPOINT s');
      await expect(insert('2026-11-01', 20)).rejects.toMatchObject({ constraint: 'sales_goal_key' });
      await client.query('ROLLBACK TO s');
      await client.query('SAVEPOINT s');
      await expect(client.query("UPDATE sales_goal SET month = '2026-12-01' WHERE id = $1", [row.id])).rejects.toSatisfy(hasCode('FA104'));
      await client.query('ROLLBACK TO s');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('painel: meta do vendedor na tabela de vendedores', () => {
  const goalsFor = (user, from, to, filters = {}) =>
    asUser(user, async (c) => (await c.query('SELECT app.dashboard_seller_goals($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);
  const put = (branch, month, seller, amount) =>
    asUser(a.admin, (c) => c.query('SELECT app.set_sales_goal($1, $2::date, $3, $4)', [branch, month, seller, amount]));

  it('proporcional aos dias do período em cada mês, somada nas filiais, sem a meta da filial', async () => {
    await put(a.branch1.id, '2026-03-01', operator.id, 3100);
    await put(a.branch2.id, '2026-03-01', operator.id, 310);
    await put(a.branch1.id, '2026-04-01', operator.id, 3000);
    await put(a.branch1.id, '2026-03-01', null, 99999);
    // Março inteiro: 3.100 + 310.
    expect(await goalsFor(a.admin, '2026-03-01', '2026-03-31')).toMatchObject({ [operator.id]: 3410 });
    // 10 dias de março (1.100 de 3.410 × 10/31) e 5 de abril (500 de 3.000 × 5/30).
    expect((await goalsFor(a.admin, '2026-03-22', '2026-04-05'))[operator.id]).toBe(Math.round((3410 * 10 / 31 + 3000 * 5 / 30) * 100) / 100);
    // Só a filial 1.
    expect((await goalsFor(a.admin, '2026-03-01', '2026-03-31', { branch: a.branch1.id }))[operator.id]).toBe(3100);
    // Período sem meta, meta tirada e quem não vê vendas.
    expect(await goalsFor(a.admin, '2026-05-01', '2026-05-31')).toEqual({});
    await put(a.branch2.id, '2026-03-01', operator.id, null);
    expect((await goalsFor(a.admin, '2026-03-01', '2026-03-31'))[operator.id]).toBe(3100);
    expect(await goalsFor(a.oneBranchUser, '2026-03-01', '2026-03-31')).toEqual({});
    expect(await goalsFor(b.admin, '2026-03-01', '2026-03-31')).toEqual({});
    await expect(goalsFor(a.admin, '2026-03-31', '2026-03-01')).rejects.toSatisfy(hasCode('FA620'));
    await expect(goalsFor(a.admin, '2025-01-01', '2026-03-01')).rejects.toSatisfy(hasCode('FA620'));
    await expect(goalsFor(a.admin, '2026-03-01', '2026-03-31', { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
  });
});

describe('painel: produtos com margem negativa', () => {
  it('do pior para o melhor, só com custo na hora da venda, com os filtros; a cancelada fica fora', async () => {
    const create = (name) => asUser(a.admin, async (c) =>
      (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode: gtin() })])).rows[0].id);
    const worst = await create('Fracionamento errado');
    const bad = await create('Abaixo do custo');
    const even = await create('No custo');
    const noCost = await create('Sem custo');
    const { rows: [purchase] } = await ownerPool.query(
      'SELECT purchase_invoice_item_id AS item FROM product_cost WHERE product_id = $1 AND branch_id = $2 LIMIT 1', [productA.id, a.branch1.id],
    );
    const before = (await ownerPool.query("SELECT (now() - interval '1 hour') AS at")).rows[0].at;
    for (const [product, cost] of [[worst, 60], [bad, 12], [even, 10]]) {
      await ownerPool.query(
        'INSERT INTO product_cost (economic_group_id, branch_id, product_id, average_cost, stock_before, entry_quantity, entry_cost, purchase_invoice_item_id, created_at) VALUES ($1, $2, $3, $4, 0, 1, $4, $5, $6)',
        [a.group.id, a.branch1.id, product, cost, purchase.item, before],
      );
    }
    const now = new Date().toISOString();
    const canceled = sale([{ product: bad, quantity: 5, price: 10 }], [['cash', 50]], now);
    const results = await push([
      ['sale', sale([{ product: bad, quantity: 2, price: 10 }, { product: worst, quantity: 3, price: 4 }, { product: even, quantity: 1, price: 10 }, { product: noCost, quantity: 1, price: 1 }], [['cash', 43]], now)],
      ['sale', canceled],
    ]);
    expect(results.map((r) => r.status)).toEqual(['applied', 'applied']);
    await ownerPool.query("SELECT app.cancel_sale_effects(s, $2, 'Cliente desistiu da compra') FROM sale s WHERE s.id = $1", [canceled.id, operator.id]);
    await refresh();
    const mine = [worst, bad, even, noCost];
    const d = await dashboard(a.admin, dateOf(6), today);
    expect(d.negative_margin.rows.filter((r) => mine.includes(r.product_id))).toEqual([
      { product_id: worst, label: expect.stringContaining('FRACIONAMENTO ERRADO'), quantity: 3, revenue: 12, cost: 180, margin: -168, margin_pct: -1400, unit_price: 4, unit_cost: 60 },
      { product_id: bad, label: expect.stringContaining('ABAIXO DO CUSTO'), quantity: 2, revenue: 20, cost: 24, margin: -4, margin_pct: -20, unit_price: 10, unit_cost: 12 },
    ]);
    const margins = d.negative_margin.rows.map((r) => r.margin);
    expect(margins).toEqual([...margins].sort((x, y) => x - y));
    expect(d.negative_margin.count).toBe(margins.length);
    expect(d.negative_margin.margin).toBe(money(margins.reduce((sum, m) => sum + m, 0)));
    // Com o filtro de produto, só ele; na filial 2, ninguém; fora do período, ninguém.
    expect((await dashboard(a.admin, dateOf(6), today, { product: bad })).negative_margin).toMatchObject({ count: 1, margin: -4 });
    expect((await dashboard(a.admin, dateOf(6), today, { branch: a.branch2.id })).negative_margin).toEqual({ count: 0, margin: 0, rows: [] });
    expect((await dashboard(a.admin, dateOf(20), dateOf(15))).negative_margin.count).toBe(0);
    expect((await dashboard(salesViewer, dateOf(6), today)).negative_margin).toBeNull();
  });
});

describe('painel: margem depois de corrigir o fracionamento', () => {
  it('a venda feita com o custo errado passa a usar o certo; a de antes da entrada continua sem custo', async () => {
    const barcode = gtin();
    const product = await asUser(a.admin, async (c) => {
      const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Caixa com 30 ${tag()}`, barcode })])).rows[0].id;
      await c.query('SELECT app.set_product_price($1, NULL, 4, NULL)', [id]);
      return id;
    });
    const sell = async (quantity) => {
      const [result] = await push([['sale', sale([{ product, quantity, price: 4 }], [['cash', money(quantity * 4)]], new Date().toISOString())]]);
      expect(result.status).toBe('applied');
    };
    await sell(1);
    // 10 caixas de R$ 60, com 30 unidades cada, lançadas como 10 unidades.
    const item = await asUser(a.admin, async (c) => {
      const emitter = branchCnpj(randomRoot(), 1);
      const number = randomInt(1, 999_999_999);
      const xml = '<nfeProc>fracionamento</nfeProc>';
      const id = (await c.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
        accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
        protocolNumber: '135260000000003', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
        emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DA CAIXA LTDA', state: 'SP' },
        totals: { products: '600.00', invoice: '600.00' },
        items: [{ number: 1, supplierCode: 'P3', barcode, description: 'CAIXA COM 30', ncm: '30049099', cfop: '6102', unit: 'CX',
                  quantity: '10.0000', unitPrice: '60', productsValue: '600.00', batches: [] }],
      }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
      await postInvoice(c, id);
      return (await c.query('SELECT id FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows[0].id;
    });
    await sell(10);
    await refresh();
    const view = () => dashboard(a.admin, today, today, { product });
    const wrong = await view();
    expect(wrong.cards.margin).toMatchObject({ current: -560, coverage_pct: 90.91 });
    expect(wrong.negative_margin.rows).toEqual([expect.objectContaining({ product_id: product, unit_price: 4, unit_cost: 60, margin: -560 })]);

    await asUser(a.admin, (c) => c.query('SELECT app.change_purchase_item_fraction($1, 30, $2)', [item, 'Caixa com 30 unidades']));
    await refresh();
    const right = await view();
    expect(right.cards.margin).toMatchObject({ current: 20, current_pct: 50, coverage_pct: 90.91 });
    expect(right.negative_margin).toEqual({ count: 0, margin: 0, rows: [] });
    expect(right.cards.revenue.current).toBe(wrong.cards.revenue.current);
  });
});
