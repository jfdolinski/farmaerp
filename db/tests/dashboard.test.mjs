import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setTerminal, setUser } from './helpers.mjs';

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
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, await roleOf('Operador de caixa'), a.branch1.id]);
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
    await c.query('SELECT app.post_purchase_invoice($1)', [id]);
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
    await c.query('SELECT app.post_purchase_invoice($1)', [id]);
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
