import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Comissões: gravadas pelo motor de regras na venda, descontadas na devolução e no cancelamento,
// e vistas no resumo e no extrato conforme a permissão.

let a;
let b;
let operator;
let seller;
let other;
let manager;
let session;
let direct;
let grouped;
let plain;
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
function barcode() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const check = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (check % 10)) % 10}`;
}

async function committed(user, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const call = (user, sql, params = []) => committed(user, (client) => client.query(sql, params).then((r) => r.rows));
let sequence = 0;
async function push(entries, terminal = a.terminal1) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    const items = entries.map(([kind, payload]) => {
      sequence += 1;
      return { id: uuidV7(), sequence, kind, payload };
    });
    const { rows } = await client.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(items)]);
    await client.query('COMMIT');
    return rows[0].r.results;
  } finally {
    client.release();
  }
}

let saleNumber = 0;
/** Venda em dinheiro. Cada linha: [produto, preço, desconto, vendedor do item]. */
function sale(lines, sellerId = seller.id, soldAt = new Date()) {
  saleNumber += 1;
  const items = lines.map(([productId, price, discount = 0, itemSeller], index) => ({
    id: uuidV7(), line: index + 1, product_id: productId, barcode_id: null, quantity: 1, unit_price: price, discount,
    total: Math.round((price - discount) * 100) / 100, batch_id: null, ...(itemSeller ? { seller_id: itemSeller } : {}),
  }));
  const subtotal = lines.reduce((sum, [, price]) => sum + price, 0);
  const discountTotal = lines.reduce((sum, [, , discount = 0]) => sum + discount, 0);
  const total = Math.round((subtotal - discountTotal) * 100) / 100;
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null,
    ...(sellerId ? { seller_id: sellerId } : {}),
    sold_at: soldAt.toISOString(), fiscal_model: '65', items,
    payments: [{ id: uuidV7(), method: 'cash', amount: total }], subtotal, discount_total: discountTotal, total,
  };
}
let returnNumber = 0;
function refund(sold, item, amount, quantity = 0.5) {
  returnNumber += 1;
  return {
    id: uuidV7(), number: returnNumber, cash_session_id: session, sale_id: sold.id, operator_id: manager.id, authorized_by: null,
    reason: 'Cliente desistiu', destination: 'credit', returned_at: new Date().toISOString(),
    items: [{ id: uuidV7(), sale_item_id: item.id, quantity, amount }], total: amount,
  };
}
const applied = async (entries) => {
  const results = await push(entries);
  expect(results.map((r) => r.status)).toEqual(entries.map(() => 'applied'));
};
const entriesOf = async (saleId) => (await ownerPool.query(
  `SELECT e.kind, e.seller_id, e.base_amount::float AS base, e.rate::float AS rate, e.amount::float AS amount, r.level
     FROM commission_entry e LEFT JOIN product_rule r ON r.id = e.rule_id
    WHERE e.sale_id = $1 ORDER BY e.created_at, e.id`, [saleId],
)).rows;
const today = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
const summary = async (user, filters = {}) =>
  (await call(user, 'SELECT app.commission_summary($1::date, $1::date, $2::jsonb) AS x', [today(), JSON.stringify(filters)]))[0].x;
const statement = async (user, sellerId, filters = {}) =>
  (await call(user, 'SELECT app.commission_statement($1, $2::date, $2::date, $3::jsonb) AS x', [sellerId, today(), JSON.stringify(filters)]))[0].x;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), a.branch1.id]);
    return user;
  };
  operator = await person(`Operador comissão ${tag()}`, 'Operador de caixa');
  seller = await person(`Vendedora comissão ${tag()}`, 'Operador de caixa');
  other = await person(`Vendedor comissão ${tag()}`, 'Operador de caixa');
  manager = await person(`Gerente comissão ${tag()}`, 'Gerente');

  const product = async (extra = {}) => {
    const code = barcode();
    const id = (await call(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto comissão ${tag()}`, barcode: code, ...extra })]))[0].id;
    await call(a.admin, 'SELECT app.set_product_price($1, NULL, $2, NULL)', [id, 100]);
    await call(a.admin, 'SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
      productLookup: code, branchId: a.branch1.id, direction: 'in', quantity: 1000, reason: 'Teste da comissão',
    })]);
    return { id, code };
  };
  // Um produto com 5% direto nele, outro com 2% pelo grupo de comissão e um sem regra.
  const groupId = (await call(a.admin, "SELECT app.create_product_group('commission', $1) AS id", [`Comissão ${tag()}`]))[0].id;
  direct = await product();
  grouped = await product({ commissionGroupId: groupId });
  plain = await product();
  await call(a.admin, 'SELECT app.create_product_rule($1::jsonb)', [JSON.stringify({ typeCode: 'commission', value: 5, level: 'product', productLookup: direct.code })]);
  await call(a.admin, 'SELECT app.create_product_rule($1::jsonb)', [JSON.stringify({ typeCode: 'commission', value: 2, level: 'commission_group', productGroupId: groupId })]);

  session = uuidV7();
  await applied([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
});
afterAll(closePools);

describe('comissões', () => {
  it('a venda grava a comissão sobre o valor pago, pela regra do motor, para o vendedor de cada item', async () => {
    // 100 com 20 de desconto a 5%; 100 a 2% pelo grupo, atendido por outro vendedor; e um sem regra.
    const sold = sale([[direct.id, 100, 20], [grouped.id, 100, 0, other.id], [plain.id, 100]]);
    await applied([['sale', sold]]);
    expect(await entriesOf(sold.id)).toEqual([
      { kind: 'sale', seller_id: seller.id, base: 80, rate: 5, amount: 4, level: 'product' },
      { kind: 'sale', seller_id: other.id, base: 100, rate: 2, amount: 2, level: 'commission_group' },
    ]);
    // Reenvio da mesma venda não duplica.
    await push([['sale', sold]]);
    expect(await entriesOf(sold.id)).toHaveLength(2);
  });

  it('venda sem vendedor não gera comissão; a regra vale pela hora da venda', async () => {
    const noSeller = sale([[direct.id, 100]], null);
    // Vendida antes de a regra existir (o caixa estava sem internet) e enviada agora.
    const before = sale([[direct.id, 100]], seller.id, new Date(Date.now() - 3 * 86400000));
    await applied([['sale', noSeller], ['sale', before]]);
    expect(await entriesOf(noSeller.id)).toEqual([]);
    expect(await entriesOf(before.id)).toEqual([]);
  });

  it('devolução desconta na proporção e nunca além do que restava', async () => {
    const sold = sale([[direct.id, 33.33]]);
    await applied([['sale', sold]]);
    await applied([['sale_return', refund(sold, sold.items[0], 10, 0.3)]]);
    await applied([['sale_return', refund(sold, sold.items[0], 23.33, 0.7)]]);
    const rows = await entriesOf(sold.id);
    expect(rows.map((r) => [r.kind, r.base, r.amount])).toEqual([['sale', 33.33, 1.67], ['return', -10, -0.5], ['return', -23.33, -1.17]]);
    expect(rows.reduce((sum, r) => sum + Math.round(r.amount * 100), 0)).toBe(0);
  });

  it('venda cancelada desconta o que restava, uma vez só', async () => {
    const sold = sale([[direct.id, 100], [grouped.id, 50]]);
    await applied([['sale', sold]]);
    await applied([['sale_return', refund(sold, sold.items[0], 40, 0.4)]]);
    await ownerPool.query("UPDATE sale SET canceled_at = now(), cancel_reason = 'Venda lançada por engano', deleted_at = now() WHERE id = $1", [sold.id]);
    await ownerPool.query('UPDATE sale SET cancel_reason = $2 WHERE id = $1', [sold.id, 'Venda lançada por engano no caixa']);
    const rows = await entriesOf(sold.id);
    expect(rows.map((r) => [r.kind, r.base, r.amount])).toEqual([
      ['sale', 100, 5], ['sale', 50, 1], ['return', -40, -2], ['cancel', -60, -3], ['cancel', -50, -1],
    ]);
  });

  it('a linha do extrato não muda nem some', async () => {
    const { rows: [row] } = await ownerPool.query('SELECT id FROM commission_entry LIMIT 1');
    await expect(ownerPool.query('UPDATE commission_entry SET amount = 0 WHERE id = $1', [row.id])).rejects.toThrow();
    await expect(call(a.admin, 'DELETE FROM commission_entry WHERE id = $1', [row.id])).rejects.toThrow();
    await expect(call(a.admin, 'INSERT INTO commission_entry (id) VALUES (uuidv7())')).rejects.toThrow(/permission denied/);
  });

  it('resumo e extrato: quem tem a permissão vê todos; quem não tem vê só o seu', async () => {
    const all = await summary(a.admin);
    expect(all.view_all).toBe(true);
    const mine = all.sellers.find((row) => row.seller_id === seller.id);
    const theirs = all.sellers.find((row) => row.seller_id === other.id);
    // Vendedora: 80 + 33,33 + 100 + 50 vendidos; tudo devolvido ou cancelado, menos a primeira venda.
    expect(mine).toMatchObject({ name: seller.name, sold: 263.33, returned: 183.33, commission: 4, sales: 3 });
    expect(theirs).toMatchObject({ sold: 100, returned: 0, commission: 2, sales: 1 });
    expect(all.total).toEqual({ sold: 363.33, returned: 183.33, commission: 6 });
    expect((await summary(a.admin, { seller: other.id })).sellers).toHaveLength(1);
    expect((await summary(a.admin, { branch: a.branch2.id })).sellers).toEqual([]);

    // Sem a permissão: só a própria linha, no resumo e no extrato.
    const own = await summary(seller);
    expect(own.view_all).toBe(false);
    expect(own.sellers.map((row) => row.seller_id)).toEqual([seller.id]);
    const detail = await statement(seller, seller.id);
    expect(detail.seller).toMatchObject({ id: seller.id, name: seller.name });
    expect(detail.total).toEqual({ sold: 263.33, returned: 183.33, commission: 4, entries: 9 });
    expect(detail.truncated).toBe(false);
    expect(detail.entries).toHaveLength(9);
    expect(detail.entries.at(-1)).toMatchObject({
      kind: 'sale', base_amount: 80, rate: 5, amount: 4, rule_level: 'product', branch_name: a.branch1.name, sale_code: expect.any(String),
    });
    await expect(statement(seller, other.id)).rejects.toSatisfy(hasCode('FA006'));
    expect((await statement(a.admin, other.id)).entries).toHaveLength(1);

    // O Gerente só passa a ver quando o perfil dele ganha a permissão.
    expect((await summary(manager)).sellers).toEqual([]);
    await ownerPool.query(
      `INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'commissions.view'`, [a.managerRole.id]);
    expect((await summary(manager)).sellers.length).toBeGreaterThanOrEqual(2);
    // Outro grupo não vê nada, e o vendedor daqui não existe para ele.
    expect((await summary(b.admin)).sellers).toEqual([]);
    await expect(statement(b.admin, seller.id)).rejects.toSatisfy(hasCode('FA006'));
  });

  it('período e filtro inválidos são recusados', async () => {
    await expect(call(a.admin, "SELECT app.commission_summary('2026-02-01', '2026-01-01', NULL)")).rejects.toSatisfy(hasCode('FA005'));
    await expect(call(a.admin, "SELECT app.commission_summary('2024-01-01', '2026-01-01', NULL)")).rejects.toSatisfy(hasCode('FA005'));
    await expect(call(a.admin, `SELECT app.commission_summary(current_date, current_date, '{"branch":"x"}')`)).rejects.toSatisfy(hasCode('FA005'));
    await expect(call(a.admin, 'SELECT app.commission_statement($1, NULL, current_date, NULL)', [seller.id])).rejects.toSatisfy(hasCode('FA005'));
  });
});
