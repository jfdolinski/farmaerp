import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setTerminal, setUser } from './helpers.mjs';

// Painel com as notas importadas: vendas (com pagamentos e canceladas), compras e devoluções de
// cliente importadas contam no período pela emissão, com o filtro de origem; nota que já é do
// sistema não conta duas vezes.
let a;
let productA;
let productB;
let today;
let importId;
let invoiceKey;
let customer;
let systemSaleKey;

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
function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}
const key = () => Array.from({ length: 44 }, () => randomInt(10)).join('');
const XML = `<nfeProc versao="4.00">${'<x/>'.repeat(40)}</nfeProc>`;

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
const refresh = () => committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dashboard', true)"),
  (c) => c.query('SELECT app.refresh_dashboard()'));
const call = (fn, filters = {}) => asUser(a.admin, async (c) =>
  (await c.query(`SELECT app.${fn}($1::date, $2::date, $3::jsonb) AS x`, [today, today, JSON.stringify(filters)])).rows[0].x);
const dashboard = (filters) => call('dashboard', filters);

/** Venda importada (NFC-e), com itens [produto, quantidade, preço] e pagamentos [tPag, valor]. */
async function importedSale({ items, payments = [], change = 0, canceled = false, accessKey: k = key(), customerId = null }) {
  const total = items.reduce((sum, [, q, p]) => sum + q * p, 0);
  const { rows: [s] } = await ownerPool.query(
    `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml, canceled_at, customer_id)
     VALUES ($1, $2, $3, $4, '65', 1, $5, now(), $6, 0, $6, $7, $8, CASE WHEN $9 THEN now() END, $10) RETURNING id`,
    [a.group.id, a.branch1.id, importId, k, randomInt(1, 999_999_999), total, change, XML, canceled, customerId],
  );
  for (const [index, [product, quantity, price]] of items.entries()) {
    await ownerPool.query(
      'INSERT INTO imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total, cfop) VALUES ($1, $2, $3, $4, $5, $6, 0, $7, \'5102\')',
      [a.group.id, s.id, index + 1, product, quantity, price, quantity * price],
    );
  }
  for (const [method, amount] of payments) {
    await ownerPool.query('INSERT INTO imported_sale_payment (economic_group_id, imported_sale_id, method, amount) VALUES ($1, $2, $3, $4)',
      [a.group.id, s.id, method, amount]);
  }
  return s.id;
}
/** Nota de entrada/saída importada, com itens [produto, quantidade, total, cfop]. */
async function importedNote(kind, items, { accessKey: k = key(), canceled = false } = {}) {
  const total = items.reduce((sum, [, , value]) => sum + value, 0);
  const { rows: [n] } = await ownerPool.query(
    `INSERT INTO imported_stock_note (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, kind, own_issued, cfop, total, xml, canceled_at)
     VALUES ($1, $2, $3, $4, '55', 1, $5, now(), $6, $7, $8, $9, $10, CASE WHEN $11 THEN now() END) RETURNING id`,
    [a.group.id, a.branch1.id, importId, k, randomInt(1, 999_999_999), kind, kind === 'own_entry', items[0][3], total, XML, canceled],
  );
  for (const [index, [product, quantity, value, cfop]] of items.entries()) {
    await ownerPool.query(
      'INSERT INTO imported_stock_note_item (economic_group_id, note_id, line, product_id, note_quantity, quantity, total, cfop) VALUES ($1, $2, $3, $4, $5, $5, $6, $7)',
      [a.group.id, n.id, index + 1, product, quantity, value, cfop],
    );
  }
  return n.id;
}

beforeAll(async () => {
  ({ a } = await createFixtures());
  today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
  const create = () => asUser(a.admin, async (c) => {
    const barcode = gtin();
    const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto importado ${tag()}`, barcode })])).rows[0].id;
    await c.query('SELECT app.set_product_price($1, NULL, 25, NULL)', [id]);
    return { id, barcode };
  });
  productA = await create();
  productB = await create();
  importId = (await ownerPool.query("INSERT INTO document_import (economic_group_id, file_name, size_bytes, created_by) VALUES ($1, 'notas.zip', 100, $2) RETURNING id", [a.group.id, a.admin.id])).rows[0].id;
  // Compra lançada no sistema (R$ 40 do A): dá saldo e custo (R$ 10) ao A.
  invoiceKey = await asUser(a.admin, async (c) => {
    const emitter = branchCnpj(randomRoot(), 1);
    const number = randomInt(1, 999_999_999);
    const k = accessKey(emitter, number);
    const xml = '<nfeProc>painel importadas</nfeProc>';
    const id = (await c.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
      accessKey: k, series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
      protocolNumber: '135260000000003', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
      emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA IMPORTADA LTDA', state: 'SP' },
      totals: { products: '40.00', invoice: '40.00' },
      items: [{ number: 1, supplierCode: 'P1', barcode: productA.barcode, description: 'ITEM', ncm: '30049099', cfop: '6102', unit: 'UN',
                quantity: '4.0000', unitPrice: '10', productsValue: '40.00', batches: [] }],
    }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
    await postInvoice(c, id);
    return k;
  });

  // Venda do sistema há 8 dias, com a NFC-e dela; a mesma nota importada não conta de novo.
  const operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  const push = (entries) => committed((c) => setTerminal(c, a.terminal1.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
    JSON.stringify(entries.map(([kind, payload], i) => ({ id: uuidV7(), sequence: Date.now() * 1000 + i, kind, payload }))),
  ])).rows[0].r.results);
  const session = uuidV7();
  const soldAt = new Date(Date.now() - 8 * 86_400_000).toISOString();
  const systemSale = {
    id: uuidV7(), number: randomInt(1, 900000), cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: soldAt, fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: productB.id, quantity: 1, unit_price: 25, discount: 0, total: 25 }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 25 }], subtotal: 25, discount_total: 0, total: 25,
  };
  expect((await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: soldAt, opening_float: 0 }], ['sale', systemSale]])).map((x) => x.status))
    .toEqual(['applied', 'applied']);
  systemSaleKey = key();
  await ownerPool.query(
    "INSERT INTO fiscal_document (economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, emitted_at, protocol, authorized_at) VALUES ($1, $2, $3, $4, '65', 1, $5, $6, 2, 1, 'authorized', $7, $8, '135260000000009', $8)",
    [a.group.id, a.branch1.id, a.terminal1.id, systemSale.id, randomInt(1, 999_999_999), systemSaleKey, XML, soldAt],
  );
  await importedSale({ items: [[productB.id, 2, 25]], payments: [['01', 50]], accessKey: systemSaleKey });
  customer = (await ownerPool.query("INSERT INTO customer (economic_group_id, person_type, document, name) VALUES ($1, 'individual', $2, $3) RETURNING id", [a.group.id, cpf(), `Cliente ${tag()}`])).rows[0].id;

  // Vendas importadas de hoje: 2 do A a R$ 10 pagas com R$ 50 em dinheiro (troco R$ 30); 1 do B a
  // R$ 15 no crédito; uma cancelada (R$ 7); e uma que é a mesma nota da compra (não conta).
  await importedSale({ items: [[productA.id, 2, 10]], payments: [['01', 50]], change: 30, customerId: customer });
  await importedSale({ items: [[productB.id, 1, 15]], payments: [['03', 10], ['17', 3], ['99', 2], ['90', 0]] });
  await importedSale({ items: [[productB.id, 1, 7]], payments: [['01', 7]], canceled: true });
  await importedSale({ items: [[productB.id, 1, 100]], payments: [['17', 100]], accessKey: invoiceKey });
  // Compras importadas: R$ 30 do B conta; a cancelada, a de entrada diversa e a nota já lançada no sistema não.
  await importedNote('purchase', [[productB.id, 3, 30, '1102']]);
  await importedNote('purchase', [[productB.id, 1, 11, '1102']], { canceled: true });
  await importedNote('other_entry', [[productB.id, 1, 13, '1949']]);
  await importedNote('purchase', [[productA.id, 4, 40, '1102']], { accessKey: invoiceKey });
  // Devoluções importadas: de cliente (R$ 12) e a entrada própria só no item com CFOP de devolução (R$ 8).
  await importedNote('customer_return', [[productA.id, 1, 12, '1202']]);
  await importedNote('own_entry', [[productA.id, 1, 8, '1202'], [productB.id, 1, 9, '1949']]);
  await refresh();
});
afterAll(closePools);

describe('painel com as notas importadas', () => {
  it('vendas, pagamentos, cancelamento, compras e devoluções importadas contam no período', async () => {
    const d = await dashboard();
    expect(d.cards).toMatchObject({
      revenue: { current: 35 }, sales: { current: 2 },
      canceled: { current: 1, current_value: 7 },
      purchases: { current: 70 }, invoices: { current: 2 },
      returns: { current: 20 },
    });
    // Margem: o A tinha custo de R$ 10 na hora da venda importada.
    expect(d.cards.margin).toMatchObject({ current: 0, coverage_pct: 57.14 });
    expect(d.tables.payments).toEqual([
      { key: 'cash', label: 'cash', current: 20, previous: 0 },
      { key: 'credit_card', label: 'credit_card', current: 10, previous: 0 },
      { key: 'pix', label: 'pix', current: 3, previous: 0 },
      { key: 'other', label: 'other', current: 2, previous: 0 },
    ]);
    expect(d.tables.sellers).toEqual([expect.objectContaining({ key: null, label: 'Sem vendedor', current: 35, sales: 2 })]);
    expect(d.tables.products.map((r) => [r.key, r.current, r.quantity])).toEqual([[productA.id, 20, 2], [productB.id, 15, 1]]);
    // Nas linhas de pagamento: sem a cancelada, sem o "sem pagamento" e sem a nota que já é do sistema.
    const lines = (await ownerPool.query("SELECT method FROM mv_dash_payment WHERE branch_id = $1 AND origin = 'import' ORDER BY method", [a.branch1.id])).rows;
    expect(lines.map((l) => l.method)).toEqual(['cash', 'credit_card', 'other', 'pix']);
    // A venda do sistema de 8 dias atrás conta uma vez só (a nota importada dela fica de fora).
    const week = await asUser(a.admin, async (c) => (await c.query('SELECT app.dashboard($1::date, $2::date, $3::jsonb) AS x', [new Date(Date.now() - 8 * 86_400_000).toLocaleDateString('en-CA', { timeZone: 'America/Sao_Paulo' }), today, '{}'])).rows[0].x);
    expect(week.cards.revenue.current).toBe(60);
    expect(d.daily.at(-1)).toMatchObject({ day: today, revenue: 35, purchases: 70 });
    expect(d.origin).toBeNull();
    // Vendas de um item só da nota importada aparecem com o número da nota.
    const single = await dashboard({ single: true });
    expect(single.single_sales).toHaveLength(2);
    expect(single.single_sales.every((s) => s.sale_id === null && /^Nota 1\/\d+$/.test(s.code))).toBe(true);
  });

  it('o filtro de origem separa o sistema das notas importadas', async () => {
    const imported = await dashboard({ origin: 'import' });
    expect(imported.origin).toBe('import');
    expect(imported.cards).toMatchObject({
      revenue: { current: 35 }, sales: { current: 2 }, canceled: { current: 1 }, purchases: { current: 30 }, invoices: { current: 1 }, returns: { current: 20 },
    });
    const system = await dashboard({ origin: 'system' });
    expect(system.cards).toMatchObject({
      revenue: { current: 0 }, sales: { current: 0 }, canceled: { current: 0 }, purchases: { current: 40 }, invoices: { current: 1 }, returns: { current: 0 },
    });
    expect(system.tables.payments).toEqual([]);
    await expect(dashboard({ origin: 'outra' })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('horários e clientes contam as vendas importadas e seguem o filtro', async () => {
    const sum = (h) => h.cells.reduce((total, c) => total + Number(c.revenue), 0);
    expect(sum(await call('dashboard_hours'))).toBe(35);
    expect(sum(await call('dashboard_hours', { origin: 'import' }))).toBe(35);
    expect(sum(await call('dashboard_hours', { origin: 'system' }))).toBe(0);
    await expect(call('dashboard_hours', { origin: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(call('dashboard_customers', { origin: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    const sales = (await ownerPool.query("SELECT origin, count(*)::int AS n, sum(total)::float AS total FROM mv_dash_customer_sale WHERE branch_id = $1 GROUP BY origin ORDER BY origin", [a.branch1.id])).rows;
    expect(sales).toEqual([{ origin: 'import', n: 2, total: 35 }, { origin: 'system', n: 1, total: 25 }]);
    expect((await call('dashboard_customers', { origin: 'import' })).cards.active.current).toBe(1);
    expect((await call('dashboard_customers', { origin: 'system' })).cards.active.current).toBe(0);
  });

  it('o giro do estoque conta a venda importada', async () => {
    const { rows: [row] } = await ownerPool.query('SELECT last_sale_day::text AS day, sold_30d::float AS sold FROM mv_dash_stock WHERE branch_id = $1 AND product_id = $2', [a.branch1.id, productA.id]);
    expect(row).toEqual({ day: today, sold: 2 });
  });
});
