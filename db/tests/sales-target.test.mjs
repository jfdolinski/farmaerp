import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Metas por quantidade, produto e fabricante: lançadas por quem tem goals.manage, com o atingido
// calculado na hora pelas vendas do mês, menos devoluções e vendas canceladas.

let a;
let b;
let operator;
let seller;
let other;
let manager;
let session;
let nivea;
let niveaTwo;
let plain;
let maker;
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
const today = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
const month = () => `${today().slice(0, 7)}-01`;
const setTarget = (user, { branch = a.branch1.id, m = month(), sellerId = null, kind, product = null, manufacturer = null, measure = null, amount }) =>
  call(user, 'SELECT app.set_sales_target($1, $2::date, $3, $4, $5, $6, $7, $8) AS id', [branch, m, sellerId, kind, product, manufacturer, measure, amount])
    .then((rows) => rows[0].id);
const targets = async (user, filters = {}) =>
  (await call(user, 'SELECT app.sales_targets($1::date, $2::jsonb) AS x', [month(), JSON.stringify(filters)]))[0].x;
const find = (list, id) => list.targets.find((t) => t.id === id);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), a.branch1.id]);
    return user;
  };
  operator = await person(`Operador meta ${tag()}`, 'Operador de caixa');
  seller = await person(`Vendedora meta ${tag()}`, 'Operador de caixa');
  other = await person(`Vendedor meta ${tag()}`, 'Operador de caixa');
  manager = await person(`Gerente meta ${tag()}`, 'Gerente');

  maker = `Fabricante Meta ${tag()}`;
  const product = async (extra = {}) => {
    const code = barcode();
    const id = (await call(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto meta ${tag()}`, barcode: code, ...extra })]))[0].id;
    await call(a.admin, 'SELECT app.set_product_price($1, NULL, $2, NULL)', [id, 100]);
    await call(a.admin, 'SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
      productLookup: code, branchId: a.branch1.id, direction: 'in', quantity: 1000, reason: 'Teste das metas',
    })]);
    return { id, code };
  };
  nivea = await product({ ownManufacturer: maker });
  niveaTwo = await product({ ownManufacturer: `  ${maker.toUpperCase()} ` });
  plain = await product();

  session = uuidV7();
  await applied([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
});
afterAll(closePools);

describe('metas por quantidade, produto e fabricante', () => {
  it('lança cada tipo, muda o valor pela mesma chave e tira', async () => {
    const quantity = await setTarget(a.admin, { kind: 'quantity', amount: 50 });
    expect(await setTarget(a.admin, { kind: 'quantity', amount: 60 })).toBe(quantity);
    const byProduct = await setTarget(a.admin, { kind: 'product', product: nivea.code, amount: 10 });
    const units = await setTarget(a.admin, { kind: 'manufacturer', manufacturer: maker.toLowerCase(), amount: 20 });
    const revenue = await setTarget(a.admin, { kind: 'manufacturer', manufacturer: maker, measure: 'revenue', amount: 1000.5 });
    expect(new Set([quantity, byProduct, units, revenue]).size).toBe(4);
    const row = (await ownerPool.query('SELECT * FROM sales_target WHERE id = $1', [units])).rows[0];
    expect(row).toMatchObject({ kind: 'manufacturer', measure: 'quantity', manufacturer_key: maker.toLowerCase(), month: expect.anything(), created_by: a.admin.id });
    expect(row.manufacturer_name.toLowerCase()).toBe(maker.toLowerCase());
    expect(Number((await ownerPool.query('SELECT amount FROM sales_target WHERE id = $1', [quantity])).rows[0].amount)).toBe(60);

    await call(a.admin, 'SELECT app.remove_sales_target($1)', [revenue]);
    expect((await ownerPool.query('SELECT deleted_at FROM sales_target WHERE id = $1', [revenue])).rows[0].deleted_at).not.toBeNull();
    expect(find(await targets(a.admin), revenue)).toBeUndefined();
    await expect(call(a.admin, 'SELECT app.remove_sales_target($1)', [revenue])).rejects.toSatisfy(hasCode('FA006'));
    // Depois de tirada, a mesma chave pode ser lançada de novo.
    expect(await setTarget(a.admin, { kind: 'manufacturer', manufacturer: maker, measure: 'revenue', amount: 900 })).not.toBe(revenue);
  });

  it('recusa meta inválida, alvo que não existe e quem não pode', async () => {
    await expect(setTarget(a.admin, { kind: 'quantity', amount: 0 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(a.admin, { kind: 'quantity', amount: 1.2345 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(a.admin, { kind: 'manufacturer', manufacturer: maker, measure: 'revenue', amount: 10.123 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(a.admin, { kind: 'outro', amount: 5 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(a.admin, { kind: 'manufacturer', manufacturer: maker, measure: 'peso', amount: 5 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(a.admin, { kind: 'quantity', m: '2019-12-01', amount: 5 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(a.admin, { kind: 'product', product: 'nao-existe', amount: 5 })).rejects.toSatisfy(hasCode('FA970'));
    await expect(setTarget(a.admin, { kind: 'manufacturer', manufacturer: `Ninguém ${tag()}`, amount: 5 })).rejects.toSatisfy(hasCode('FA534'));
    await expect(setTarget(a.admin, { kind: 'manufacturer', manufacturer: ' ', amount: 5 })).rejects.toSatisfy(hasCode('FA534'));
    await expect(setTarget(a.admin, { kind: 'quantity', sellerId: b.admin.id, amount: 5 })).rejects.toSatisfy(hasCode('FA006'));
    await expect(setTarget(a.admin, { kind: 'quantity', branch: b.branch1.id, amount: 5 })).rejects.toSatisfy(hasCode('FA006'));
    await expect(setTarget(seller, { kind: 'quantity', amount: 5 })).rejects.toSatisfy(hasCode('FA002'));
    const id = await setTarget(a.admin, { kind: 'quantity', sellerId: other.id, amount: 5 });
    await expect(call(seller, 'SELECT app.remove_sales_target($1)', [id])).rejects.toSatisfy(hasCode('FA002'));
    await expect(call(b.admin, 'SELECT app.remove_sales_target($1)', [id])).rejects.toSatisfy(hasCode('FA006'));
  });

  it('o atingido sai das vendas na hora, por vendedor, produto e fabricante, menos devolução e cancelamento', async () => {
    const before = await targets(a.admin);
    const base = (kind, extra = {}) => before.targets.find((t) => t.kind === kind && t.seller_id === null
      && Object.entries(extra).every(([k, v]) => t[k] === v));
    const branchQuantity = base('quantity');
    const branchProduct = base('product');
    const branchUnits = base('manufacturer', { measure: 'quantity' });
    const branchRevenue = base('manufacturer', { measure: 'revenue' });
    const sellerQuantity = await setTarget(a.admin, { kind: 'quantity', sellerId: seller.id, amount: 4 });
    const sellerRevenue = await setTarget(a.admin, { kind: 'manufacturer', sellerId: seller.id, manufacturer: maker, measure: 'revenue', amount: 400 });
    const start = { q: branchQuantity.achieved, p: branchProduct.achieved, u: branchUnits.achieved, r: branchRevenue.achieved };

    // A vendedora vende um de cada fabricante-alvo (um com desconto) e um sem fabricante; o outro vendedor atende um item.
    const sold = sale([[nivea.id, 100, 20], [niveaTwo.id, 100, 0, other.id], [plain.id, 100]]);
    await applied([['sale', sold]]);
    let now = await targets(a.admin);
    expect(find(now, branchQuantity.id).achieved - start.q).toBe(3);
    expect(find(now, branchProduct.id).achieved - start.p).toBe(1);
    expect(find(now, branchUnits.id).achieved - start.u).toBe(2);
    expect(find(now, branchRevenue.id).achieved - start.r).toBe(180);
    expect(find(now, sellerQuantity)).toMatchObject({ achieved: 2, amount: 4, pct: 50, seller_name: seller.name });
    expect(find(now, sellerRevenue)).toMatchObject({ achieved: 80, amount: 400, pct: 20, manufacturer: expect.any(String) });
    expect(now).toMatchObject({ month: month(), days: expect.any(Number), elapsed: expect.any(Number) });
    expect(find(now, sellerQuantity).projection).toBeGreaterThanOrEqual(2);

    // Devolve metade do primeiro item: desconta meia unidade e o valor devolvido.
    await applied([['sale_return', refund(sold, sold.items[0], 40, 0.5)]]);
    now = await targets(a.admin);
    expect(find(now, branchUnits.id).achieved - start.u).toBe(1.5);
    expect(find(now, branchRevenue.id).achieved - start.r).toBe(140);
    expect(find(now, sellerQuantity).achieved).toBe(1.5);
    expect(find(now, sellerRevenue).achieved).toBe(40);

    // Venda cancelada sai inteira (e a devolução dela não desconta de novo).
    await ownerPool.query("UPDATE sale SET canceled_at = now(), cancel_reason = 'Venda lançada por engano', deleted_at = now() WHERE id = $1", [sold.id]);
    now = await targets(a.admin);
    expect(find(now, branchQuantity.id).achieved - start.q).toBe(0);
    expect(find(now, branchRevenue.id).achieved - start.r).toBe(0);
    expect(find(now, sellerQuantity).achieved).toBe(0);

    // Venda de outro mês não conta.
    await applied([['sale', sale([[nivea.id, 100]], seller.id, new Date(Date.now() - 40 * 86400000))]]);
    expect(find(await targets(a.admin), sellerQuantity).achieved).toBe(0);
  });

  it('quem não tem a permissão vê só as próprias metas; outra rede não vê nada', async () => {
    const all = await targets(a.admin);
    expect(all.targets.length).toBeGreaterThanOrEqual(6);
    expect(all.branches.find((x) => x.branch_id === a.branch1.id)).toMatchObject({ can_manage: true });
    expect(all.sellers.some((x) => x.seller_id === seller.id && x.branch_id === a.branch1.id)).toBe(true);
    const mine = await targets(seller);
    expect(mine.sellers).toEqual([]);
    expect(mine.targets.length).toBeGreaterThan(0);
    expect(mine.targets.every((t) => t.seller_id === seller.id && t.can_manage === false)).toBe(true);
    // O gerente (vê as vendas da filial) vê todas.
    expect((await targets(manager)).targets.length).toBe(all.targets.length);
    expect((await targets(a.admin, { seller: seller.id })).targets.every((t) => t.seller_id === seller.id)).toBe(true);
    expect((await targets(b.admin)).targets).toEqual([]);
    await expect(targets(a.admin, { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('lista os fabricantes da rede sem repetir', async () => {
    const names = (await call(a.admin, 'SELECT name FROM app.list_manufacturers($1)', [maker.slice(0, 12)])).map((r) => r.name.toLowerCase());
    expect(names.filter((n) => n === maker.toLowerCase())).toHaveLength(1);
    expect((await call(b.admin, 'SELECT name FROM app.list_manufacturers($1)', [maker]))).toEqual([]);
  });

  it('as regras da tabela: tipo, alvo, medida, chave e colunas que não mudam', async () => {
    const client = await ownerPool.connect();
    try {
      const insert = (extra) => {
        const row = { economic_group_id: a.group.id, branch_id: a.branch2.id, month: '2026-11-01', kind: 'quantity', measure: 'quantity', amount: 5, ...extra };
        const keys = Object.keys(row);
        return client.query(`INSERT INTO sales_target (${keys.join(', ')}) VALUES (${keys.map((_, i) => `$${i + 1}`).join(', ')}) RETURNING id`, keys.map((k) => row[k]));
      };
      for (const [extra, constraint] of [
        [{ month: '2026-11-02' }, 'sales_target_month_check'], [{ amount: 0 }, 'sales_target_amount_check'],
        [{ kind: 'x' }, 'sales_target_kind_check'], [{ measure: 'x' }, 'sales_target_measure_check'],
        [{ kind: 'product' }, 'sales_target_scope_check'], [{ measure: 'revenue' }, 'sales_target_scope_check'],
        [{ kind: 'manufacturer', manufacturer_name: 'ACME', manufacturer_key: 'outra' }, 'sales_target_scope_check'],
      ]) {
        await expect(insert(extra)).rejects.toMatchObject({ constraint });
      }
      const row = (await insert({})).rows[0];
      await expect(insert({})).rejects.toMatchObject({ constraint: 'sales_target_key' });
      await expect(client.query("UPDATE sales_target SET kind = 'product' WHERE id = $1", [row.id])).rejects.toSatisfy(hasCode('FA104'));
      await expect(client.query('DELETE FROM sales_target WHERE id = $1', [row.id])).rejects.toThrow();
    } finally {
      client.release();
    }
  });
});

describe('meta de cupons', () => {
  it('conta as vendas que valem, da filial e do vendedor, sem olhar valor', async () => {
    const branchGoal = await setTarget(a.admin, { kind: 'coupons', amount: 500 });
    const sellerGoal = await setTarget(a.admin, { kind: 'coupons', sellerId: seller.id, amount: 200 });
    expect(await setTarget(a.admin, { kind: 'coupons', amount: 600 })).toBe(branchGoal);
    await expect(setTarget(a.admin, { kind: 'coupons', amount: 10.5 })).rejects.toSatisfy(hasCode('FA533'));
    await expect(setTarget(operator, { kind: 'coupons', amount: 10 })).rejects.toSatisfy(hasCode('FA002'));

    const before = await targets(a.admin);
    // Duas vendas da vendedora (uma com dois itens: é um cupom só) e uma de outro vendedor.
    await applied([
      ['sale', sale([[plain.id, 100], [nivea.id, 100]])],
      ['sale', sale([[plain.id, 100]])],
      ['sale', sale([[plain.id, 100]], other.id)],
    ]);
    const after = await targets(a.admin);
    expect(find(after, branchGoal)).toMatchObject({ kind: 'coupons', measure: 'quantity', amount: 600, seller_id: null });
    expect(find(after, branchGoal).achieved - find(before, branchGoal).achieved).toBe(3);
    expect(find(after, sellerGoal).achieved - find(before, sellerGoal).achieved).toBe(2);
  });

  it('a grade da escala reparte a meta do mês pelo movimento das últimas semanas', async () => {
    // Uma venda de ontem ao meio-dia: o histórico passa a existir e pesa só naquele dia da semana e hora.
    const yesterday = new Date(Date.now() - 24 * 3600 * 1000);
    const noon = new Date(`${new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(yesterday)}T12:30:00-03:00`);
    await applied([['sale', sale([[plain.id, 100]], seller.id, noon)]]);
    const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0].id;
    const weekHours = [0, 1, 2, 3, 4, 5, 6].map((weekday) => ({ weekday, closed: false, open: '08:00', close: '22:00' }));
    await call(a.admin, 'SELECT app.save_schedule_setting($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ weekHours, couponCapacity: [{ roleId: role, perHour: 10 }] })]);
    await setTarget(a.admin, { kind: 'coupons', m: month(), amount: 600 });

    const from = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date(Date.now() + 6 * 24 * 3600 * 1000));
    const grid = (await call(a.admin, 'SELECT app.schedule_grid($1, $2::date, 1) AS x', [a.branch1.id, from]))[0].x;
    expect(grid.has_history).toBe(true);
    expect(grid.setting.coupon_capacity).toEqual([{ roleId: role, perHour: 10 }]);
    // Daqui a 6 dias é o mesmo dia da semana de ontem: toda a demanda do dia cai na hora do meio-dia.
    const withDemand = grid.demand.filter((row) => Number(row.coupons) > 0);
    expect(withDemand.map((row) => row.hour)).toEqual([12]);
    expect(withDemand[0].roles).toEqual([{ role_id: role, people: Math.ceil(Number(withDemand[0].coupons) / 10) }]);
    if (from.slice(0, 7) === month().slice(0, 7)) expect(grid.coupon_goals).toEqual([{ month: month(), amount: 600 }]);
  });
});
