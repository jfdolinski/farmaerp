import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Desconto DVA: verba do mês por loja, concorrentes, reserva no caixa, confirmação pela venda,
// cancelamento, devolução e painel.

let a;
let b;
/** Operador com a permissão do DVA, e outro sem. */
let operator;
let plain;
let manager;
let session;
let product;
let other;
let competitor;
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
async function asTerminal(sql, params = [], terminal = a.terminal1) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows[0];
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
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



const MONTH = "date_trunc('month', app.local_today())::date";
const month = async (shift = 0) => (await ownerPool.query(`SELECT (${MONTH} + make_interval(months => $1))::date::text AS m`, [shift])).rows[0].m;
const budget = (amount, maxPerSale = null, branches = [a.branch1.id], user = a.admin) =>
  call(user, 'SELECT app.set_dva_budget($1::jsonb)', [JSON.stringify({ branchIds: branches, amount, maxPerSale })]);
const addCompetitor = (name, branches = [a.branch1.id], user = a.admin) =>
  call(user, 'SELECT app.create_dva_competitor($1::jsonb)', [JSON.stringify({ branchIds: branches, name })]);
const panel = async (user = a.admin, at = null, branch = a.branch1.id) =>
  (await call(user, 'SELECT app.dva_panel($1, $2) AS r', [at ?? await month(), branch]))[0].r;
const store = async (at = null) => (await panel(a.admin, at)).branches[0];
/** Verba que deixa exatamente [free] de saldo, contando o que os outros testes já usaram. */
const leave = async (free, maxPerSale = null) => {
  const now = await store();
  await budget(Number((now.used + now.reserved + free).toFixed(2)), maxPerSale);
};

const options = (ref = uuidV7(), user = operator, terminal = a.terminal1) =>
  asTerminal('SELECT app.pdv_dva_options($1, $2) AS r', [user.id, ref], terminal).then((r) => r.r);
/** DVA de um item de R$ 100 que o concorrente vende a R$ 80, salvo o que [change] trocar. */
const reserve = (change = {}, terminal = a.terminal1) => asTerminal('SELECT app.pdv_dva_reserve($1::jsonb) AS r', [JSON.stringify({
  user_id: operator.id, sale_ref: uuidV7(), competitor_id: competitor, scope: 'item', product_id: product, quantity: 1,
  our_total: 100, competitor_price: 80, amount: 20, replaces: null, ...change,
})], terminal).then((r) => r.r);
const wholeSale = (change = {}) => reserve({ scope: 'sale', product_id: null, quantity: null, ...change });
const release = (ids, terminal = a.terminal1) => asTerminal('SELECT app.pdv_dva_release($1::uuid[])', [ids], terminal);
const useOf = async (id) => (await ownerPool.query('SELECT status, sale_id, amount::float AS amount FROM dva_use WHERE id = $1', [id])).rows[0];

let saleNumber = 0;
/** Venda em dinheiro a R$ 100 a unidade. [lines]: {product, quantity, dva, coupon}; [uses]: [reserva, valor, linha ou nada]. */
function sale(lines, uses = [], change = {}) {
  saleNumber += 1;
  const cents = (value) => Math.round(value * 100) / 100;
  const items = lines.map(({ product: id = product, quantity = 1, dva = 0, coupon = 0 }, i) => ({
    id: uuidV7(), line: i + 1, product_id: id, barcode_id: null, quantity, unit_price: 100, discount: cents(dva + coupon),
    ...(coupon ? { coupon_discount: coupon } : {}), ...(dva ? { dva_discount: dva } : {}), total: cents(quantity * 100 - dva - coupon), batch_id: null,
  }));
  const sum = (pick) => cents(items.reduce((total, item) => total + pick(item), 0));
  const total = sum((item) => item.total);
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null,
    sold_at: new Date().toISOString(), fiscal_model: '65', items, payments: [{ id: uuidV7(), method: 'cash', amount: total }],
    subtotal: sum((item) => item.quantity * item.unit_price), discount_total: sum((item) => item.discount), total,
    dva_uses: uses.map(([id, amount, line]) => ({ reservation_id: id, amount, product_id: line ? items[line - 1].product_id : null })), ...change,
  };
}
const pushSale = async (sold) => (await push([['sale', sold]]))[0];
const alerts = async (saleId) => (await ownerPool.query(
  "SELECT kind, detail FROM sale_alert WHERE sale_id = $1 AND kind IN ('dva', 'coupon', 'discount_above_rule', 'discount_above_limit', 'auto_discount') ORDER BY kind, created_at", [saleId],
)).rows;
const cancel = (saleId) => ownerPool.query("SELECT app.cancel_sale_effects(s, NULL, 'Cancelada no teste do DVA') FROM sale s WHERE s.id = $1", [saleId]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role, a.branch1.id]);
    return user;
  };
  const special = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `DVA ${tag().toUpperCase()}`])).rows[0].id;
  await ownerPool.query(
    "INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('sales.sell', 'sales.dva_discount') AND deleted_at IS NULL", [special]);
  operator = await person(`Operador DVA ${tag()}`, special);
  plain = await person(`Operador sem DVA ${tag()}`, await roleOf('OPERADOR DE CAIXA'));
  manager = await person(`Gerente DVA ${tag()}`, await roleOf('GERENTE'));
  const create = async () => {
    let base = '';
    for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
    const check = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
    const barcode = `${base}${(10 - (check % 10)) % 10}`;
    const { id } = (await call(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto DVA ${tag()}`, barcode })]))[0];
    await call(a.admin, 'SELECT app.set_product_price($1, NULL, $2, NULL)', [id, 100]);
    await call(a.admin, 'SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
      productLookup: barcode, branchId: a.branch1.id, direction: 'in', quantity: 1000, reason: 'Teste do DVA',
    })]);
    return id;
  };
  product = await create();
  other = await create();
  session = uuidV7();
  const opened = await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened[0].status).toBe('applied');
});
afterAll(closePools);

describe('verba e concorrentes', () => {
  it('sem verba, o caixa não lança; zero também desliga', async () => {
    await expect(options()).rejects.toSatisfy(hasCode('FA461'));
    await budget(0);
    await expect(options()).rejects.toSatisfy(hasCode('FA461'));
    await budget(500);
    expect(await options()).toMatchObject({ remaining: 500, max_per_sale: null, available: 500, competitors: [] });
  });

  it('confere os dados e a permissão de descontos', async () => {
    await expect(budget(-1)).rejects.toSatisfy(hasCode('FA459'));
    await expect(budget(10, 0)).rejects.toSatisfy(hasCode('FA459'));
    await expect(budget(10, null, [])).rejects.toSatisfy(hasCode('FA459'));
    await expect(budget(10, null, [b.branch1.id])).rejects.toSatisfy(hasCode('FA002'));
    await expect(budget(10, null, [a.branch1.id], operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(addCompetitor('Rede', [a.branch1.id], operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(addCompetitor(' x ')).rejects.toSatisfy(hasCode('FA459'));
    await expect(panel(operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(panel(a.admin, '2027-01-15')).rejects.toSatisfy(hasCode('FA005'));
  });

  it('concorrente por loja, em maiúsculas, sem repetir; removido sai do caixa', async () => {
    await addCompetitor(' Rede do Centro ');
    // Na loja 2 é novo; na 1 já existe e fica como está.
    await addCompetitor('rede do centro', [a.branch1.id, a.branch2.id]);
    await expect(addCompetitor('REDE DO CENTRO', [a.branch1.id, a.branch2.id])).rejects.toSatisfy(hasCode('FA460'));
    await addCompetitor('Outra');
    const list = (await options()).competitors;
    expect(list.map((row) => row.name)).toEqual(['OUTRA', 'REDE DO CENTRO']);
    competitor = list[1].id;
    await expect(call(operator, 'SELECT app.remove_dva_competitor($1)', [list[0].id])).rejects.toSatisfy(hasCode('FA002'));
    await expect(call(b.admin, 'SELECT app.remove_dva_competitor($1)', [list[0].id])).rejects.toSatisfy(hasCode('FA006'));
    await call(a.admin, 'SELECT app.remove_dva_competitor($1)', [list[0].id]);
    expect((await options()).competitors).toEqual([{ id: competitor, name: 'REDE DO CENTRO' }]);
    await expect(reserve({ competitor_id: list[0].id })).rejects.toSatisfy(hasCode('FA006'));
  });

  it('a verba vale deste mês em diante: o mês passado não muda e a sobra não acumula', async () => {
    expect(await store(await month(-1))).toMatchObject({ amount: null, remaining: null, used: 0 });
    expect(await store(await month(1))).toMatchObject({ amount: 500, used: 0, reserved: 0, remaining: 500 });
  });
});

describe('reserva no caixa', () => {
  it('só com a permissão, e só até o preço do concorrente', async () => {
    await expect(options(uuidV7(), plain)).rejects.toSatisfy(hasCode('FA002'));
    await expect(reserve({ user_id: plain.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(reserve({ user_id: b.admin.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(reserve({ amount: 20.01 })).rejects.toSatisfy(hasCode('FA462'));
    await expect(reserve({ competitor_price: 100, amount: 1 })).rejects.toSatisfy(hasCode('FA462'));
    await expect(wholeSale({ our_total: 200, competitor_price: 190, amount: 11 })).rejects.toSatisfy(hasCode('FA462'));
    // No item, o preço do concorrente é da unidade: 3 × 80.
    const three = await reserve({ quantity: 3, our_total: 300, amount: 60 });
    await expect(reserve({ quantity: 3, our_total: 300, amount: 61 })).rejects.toSatisfy(hasCode('FA462'));
    await release([three.reservation_id]);
  });

  it('segura a verba, devolve ao liberar e a troca do lançamento não conta duas vezes', async () => {
    await leave(25);
    const ref = uuidV7();
    const first = await reserve({ sale_ref: ref });
    expect(first).toMatchObject({ amount: 20, remaining: 5 });
    expect(await store()).toMatchObject({ reserved: 20, remaining: 5 });
    await expect(reserve({}, a.terminal1)).rejects.toSatisfy(hasCode('FA463'));
    // O mesmo item lançado de novo troca o anterior.
    const second = await reserve({ sale_ref: ref, competitor_price: 75, amount: 25, replaces: first.reservation_id });
    expect(second.remaining).toBe(0);
    expect((await useOf(first.reservation_id)).status).toBe('released');
    // Só o caixa que reservou libera.
    await release([second.reservation_id], a.terminal2);
    expect((await useOf(second.reservation_id)).status).toBe('reserved');
    await release([second.reservation_id]);
    expect(await store()).toMatchObject({ reserved: 0, remaining: 25 });
  });

  it('dois pedidos ao mesmo tempo não gastam o mesmo saldo', async () => {
    await leave(30);
    const results = await Promise.allSettled([reserve(), reserve()]);
    expect(results.map((r) => r.status).sort()).toEqual(['fulfilled', 'rejected']);
    expect(results.find((r) => r.status === 'rejected').reason).toSatisfy(hasCode('FA463'));
    await release([results.find((r) => r.status === 'fulfilled').value.reservation_id]);
  });

  it('máximo por venda soma os lançamentos da mesma venda', async () => {
    await leave(100, 30);
    const ref = uuidV7();
    const first = await reserve({ sale_ref: ref });
    expect(await options(ref)).toMatchObject({ remaining: 80, max_per_sale: 30, available: 10 });
    await expect(wholeSale({ sale_ref: ref, our_total: 180, competitor_price: 160, amount: 11 })).rejects.toSatisfy(hasCode('FA464'));
    const second = await wholeSale({ sale_ref: ref, our_total: 180, competitor_price: 160, amount: 10 });
    // Outra venda tem o máximo dela.
    expect(await options()).toMatchObject({ remaining: 70, available: 30 });
    await release([first.reservation_id, second.reservation_id]);
    expect(await options()).toMatchObject({ remaining: 100, available: 30 });
  });

  it('reserva de mais de duas horas não segura a verba, e a venda que chega com ela vale', async () => {
    await leave(20);
    const stale = await reserve();
    await ownerPool.query('ALTER TABLE dva_use DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query("UPDATE dva_use SET reserved_at = now() - interval '3 hours' WHERE id = $1", [stale.reservation_id]);
    } finally {
      await ownerPool.query('ALTER TABLE dva_use ENABLE TRIGGER block_immutable_columns');
    }
    expect(await store()).toMatchObject({ reserved: 0, remaining: 20 });
    const sold = sale([{ dva: 20 }], [[stale.reservation_id, 20, 1]]);
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await alerts(sold.id)).toEqual([]);
    expect(await useOf(stale.reservation_id)).toMatchObject({ status: 'confirmed', sale_id: sold.id });
    expect((await store()).remaining).toBe(0);
  });
});

describe('venda com DVA', () => {
  it('no item e na nota: confirma sem alerta, não conta como desconto manual e aparece no painel', async () => {
    await leave(100);
    const ref = uuidV7();
    const item = await reserve({ sale_ref: ref });
    const whole = await wholeSale({ sale_ref: ref, our_total: 180, competitor_price: 170, amount: 10 });
    const before = (await store()).used;
    const sold = sale([{ dva: 25 }, { product: other, dva: 5 }], [[item.reservation_id, 20, 1], [whole.reservation_id, 10]]);
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await alerts(sold.id)).toEqual([]);
    expect(await store()).toMatchObject({ used: before + 30, reserved: 0, remaining: 70 });
    const detail = (await call(a.admin, 'SELECT app.sale_detail($1) AS r', [sold.id]))[0].r;
    expect(detail.items.map((row) => [row.discount, row.dva_discount])).toEqual([[25, 25], [5, 5]]);
    // Nas últimas vendas do produto, o DVA não é desconto do operador.
    const last = (await asTerminal('SELECT app.pdv_product_sales($1, $2) AS r', [operator.id, product])).r;
    expect(last[0]).toMatchObject({ discount: 0, total: 75 });
    const uses = (await panel()).uses.filter((row) => row.sale_id === sold.id);
    expect(uses).toHaveLength(2);
    expect(uses.find((row) => row.scope === 'item')).toMatchObject({
      status: 'confirmed', amount: 20, competitor_name: 'REDE DO CENTRO', our_total: 100, competitor_price: 80, quantity: 1,
    });
    expect(uses.find((row) => row.scope === 'sale')).toMatchObject({ amount: 10, product_name: null, our_total: 180, competitor_price: 170 });
  });

  it('com cupom em percentual, a base do cupom não perde o DVA', async () => {
    await leave(100);
    const code = `D${tag()}`.toUpperCase();
    await call(a.admin, 'SELECT app.create_coupon_campaign($1::jsonb)', [JSON.stringify({
      name: `Dva ${tag()}`, origin: 'code', discountKind: 'percent', discountValue: 10, minTotal: 90, code,
    })]);
    const coupon = (await asTerminal('SELECT app.pdv_coupon_reserve($1, NULL) AS r', [code])).r;
    const held = await reserve({ our_total: 90, competitor_price: 70, amount: 20 });
    const sold = sale([{ coupon: 10, dva: 20 }], [[held.reservation_id, 20, 1]], { coupon_use: { reservation_id: coupon.reservation_id } });
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await alerts(sold.id)).toEqual([]);
  });

  it('produto em dois itens (lotes): o lançamento conta a soma deles', async () => {
    await leave(100);
    const held = await reserve({ quantity: 3, our_total: 300, amount: 60 });
    const sold = sale([{ quantity: 2, dva: 40 }, { dva: 20 }], [[held.reservation_id, 60, 1]]);
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await alerts(sold.id)).toEqual([]);
  });

  it('o que não bate vira alerta: reserva repetida e valor acima', async () => {
    await leave(100);
    const held = await reserve();
    const above = sale([{ dva: 30 }], [[held.reservation_id, 30, 1]]);
    expect((await pushSale(above)).status).toBe('applied');
    expect(await alerts(above.id)).toEqual([{ kind: 'dva', detail: { problem: 'amount', amount: 30, expected: 20 } }]);
    const repeated = sale([{ dva: 5 }], [[held.reservation_id, 5, 1]]);
    expect((await pushSale(repeated)).status).toBe('applied');
    expect(await alerts(repeated.id)).toEqual([{ kind: 'dva', detail: { problem: 'reservation', amount: 5, expected: null } }]);
    // Nota toda: o concorrente cobra 190 por tudo; só cabiam 10.
    const whole = await wholeSale({ our_total: 300, competitor_price: 190, amount: 50 });
    const less = sale([{ dva: 25 }, { product: other, dva: 25 }], [[whole.reservation_id, 50]]);
    expect((await pushSale(less)).status).toBe('applied');
    expect(await alerts(less.id)).toEqual([{ kind: 'dva', detail: { problem: 'amount', amount: 50, expected: 10 } }]);
  });

  it('venda malformada é recusada', async () => {
    const id = uuidV7();
    for (const wrong of [
      sale([{ dva: 10 }]),
      sale([{ dva: 10 }], [[id, 9, 1]]),
      sale([{}], [[id, 0, 1]]),
      sale([{ dva: 10 }], [['x', 10, 1]]),
      sale([{ dva: 10 }], [], { dva_uses: [{ reservation_id: id, amount: 10, product_id: uuidV7() }] }),
    ]) {
      expect((await pushSale(wrong)).code).toBe('FA962');
    }
    const above = sale([{ dva: 10 }], [[id, 10, 1]]);
    above.items[0].discount = 5;
    above.items[0].total = 95;
    expect((await pushSale(above)).code).toBe('FA962');
  });

  it('devolução devolve a parte do que voltou; cancelamento devolve tudo', async () => {
    await leave(100);
    const held = await reserve({ quantity: 2, our_total: 200, amount: 40 });
    const sold = sale([{ quantity: 2, dva: 40 }], [[held.reservation_id, 40, 1]]);
    expect((await pushSale(sold)).status).toBe('applied');
    expect((await store()).remaining).toBe(60);
    const returned = await push([['sale_return', {
      id: uuidV7(), number: 900 + saleNumber, cash_session_id: session, sale_id: sold.id, operator_id: manager.id, authorized_by: null,
      reason: 'Cliente desistiu', destination: 'cash', returned_at: new Date().toISOString(),
      items: [{ id: uuidV7(), sale_item_id: sold.items[0].id, quantity: 1, amount: 80 }], total: 80,
    }]]);
    expect(returned[0].status).toBe('applied');
    expect((await store()).remaining).toBe(80);

    const second = await reserve();
    const canceled = sale([{ dva: 20 }], [[second.reservation_id, 20, 1]]);
    await pushSale(canceled);
    expect((await store()).remaining).toBe(60);
    await cancel(canceled.id);
    expect((await store()).remaining).toBe(80);
    expect((await panel()).uses.find((row) => row.sale_id === canceled.id)).toMatchObject({ status: 'released' });
  });

  it('a verba é do mês da venda, e quem não é da loja não vê', async () => {
    await leave(50);
    const held = await reserve();
    const now = await store();
    const sold = sale([{ dva: 20 }], [[held.reservation_id, 20, 1]], {
      sold_at: (await ownerPool.query(`SELECT to_char((${MONTH} - 1 + time '12:00') AT TIME ZONE 'America/Sao_Paulo' AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS t`)).rows[0].t,
    });
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await store()).toMatchObject({ used: now.used, reserved: 0, remaining: 50 });
    expect(await store(await month(-1))).toMatchObject({ used: 20, amount: null, remaining: null });
    await expect(panel(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    expect(await call(b.admin, 'SELECT id FROM v_dva_use')).toEqual([]);
  });
});
