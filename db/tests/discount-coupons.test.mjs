import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Cupons de desconto: cadastro, cupom ganho por compras no período, código de divulgador, reserva no
// caixa, confirmação pela venda, cancelamento e apuração.

let a;
let b;
let operator;
let manager;
let session;
/** Produto do departamento participante e outro, sem departamento. */
let inside;
let outside;
let department;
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
// CPF de teste, gerado ao acaso (nunca de pessoa real).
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


const newCustomer = async () => (await call(a.admin, 'SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({
  personType: 'individual', document: cpf(), name: `Cliente cupom ${tag()}`,
})]))[0].id;
const today = async (plus = 0) => (await ownerPool.query('SELECT (app.local_today() + $1::int)::text AS d', [plus])).rows[0].d;

/** Cupom novo: por compras no período, de R$ 15 a partir de R$ 60, salvo o que [change] trocar. */
const period = (change = {}) => ({
  name: `Volte ${tag()}`, origin: 'period', discountKind: 'amount', discountValue: 15, minTotal: 60,
  periodTotal: 300, periodDays: 30, validityDays: 30, ...change,
});
const byCode = (change = {}) => ({ name: `Codigo ${tag()}`, origin: 'code', discountKind: 'percent', discountValue: 10, code: `X${tag()}`, ...change });
const create = async (data, user = a.admin) => (await call(user, 'SELECT app.create_coupon_campaign($1::jsonb) AS id', [JSON.stringify(data)]))[0].id;
const status = (id, action, user = a.admin) => call(user, 'SELECT app.set_coupon_campaign_status($1, $2)', [id, action]);
const list = async (user = a.admin, branch = null) =>
  (await call(user, 'SELECT app.coupon_campaigns($1, $2, $3) AS r', [await today(-5), await today(), branch]))[0].r;
const row = async (id, user = a.admin) => (await list(user)).rows.find((item) => item.id === id);

const reserve = (code, customerId = null, terminal = a.terminal1) =>
  asTerminal('SELECT app.pdv_coupon_reserve($1, $2) AS r', [code, customerId], terminal).then((r) => r.r);
const release = (id, terminal = a.terminal1) => asTerminal('SELECT app.pdv_coupon_release($1)', [id], terminal);
/** Cupons desta campanha ganhos com a venda (as campanhas dos outros testes ficam de fora). */
const award = async (campaign, sold, terminal = a.terminal1) =>
  (await asTerminal('SELECT app.pdv_coupon_award($1::jsonb) AS r', [JSON.stringify({
    sale_id: sold.id, customer_id: sold.customer_id, items: sold.items.map((item) => ({ product_id: item.product_id, total: item.total })),
  })], terminal)).r.filter((coupon) => coupon.campaign_id === campaign);

let saleNumber = 0;
/** Venda em dinheiro a R$ 100 a unidade. [lines]: [produto, quantidade, parte do cupom]. */
function sale(customerId, lines, reservation = null) {
  saleNumber += 1;
  const items = lines.map(([productId, quantity, coupon = 0], i) => ({
    id: uuidV7(), line: i + 1, product_id: productId, barcode_id: null, quantity, unit_price: 100, discount: coupon,
    coupon_discount: coupon, total: Math.round((quantity * 100 - coupon) * 100) / 100, batch_id: null,
  }));
  const sum = (pick) => Math.round(items.reduce((total, item) => total + pick(item), 0) * 100) / 100;
  const total = sum((item) => item.total);
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: customerId,
    sold_at: new Date().toISOString(), fiscal_model: '65', items, payments: [{ id: uuidV7(), method: 'cash', amount: total }],
    subtotal: sum((item) => item.quantity * item.unit_price), discount_total: sum((item) => item.discount), total,
    ...(reservation ? { coupon_use: { reservation_id: reservation } } : {}),
  };
}
const pushSale = async (sold) => (await push([['sale', sold]]))[0];
const useOf = async (id) => (await ownerPool.query('SELECT status, sale_id, amount::float AS amount FROM coupon_use WHERE id = $1', [id])).rows[0];
const alerts = async (saleId) => (await ownerPool.query(
  "SELECT kind, detail FROM sale_alert WHERE sale_id = $1 AND kind IN ('coupon', 'discount_above_rule', 'discount_above_limit', 'auto_discount') ORDER BY kind", [saleId],
)).rows;
const cancel = (saleId) => ownerPool.query("SELECT app.cancel_sale_effects(s, NULL, 'Cancelada no teste do cupom') FROM sale s WHERE s.id = $1", [saleId]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), a.branch1.id]);
    return user;
  };
  operator = await person(`Operador cupom ${tag()}`, 'OPERADOR DE CAIXA');
  manager = await person(`Gerente cupom ${tag()}`, 'GERENTE');
  const level = async (n, parent) => (await ownerPool.query(
    'INSERT INTO product_category (economic_group_id, level, parent_id, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, n, parent, `CUPOM ${n} ${tag().toUpperCase()}`],
  )).rows[0].id;
  department = await level(1, null);
  const subcategory = await level(3, await level(2, department));
  const product = async (category) => {
    let base = '';
    for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
    const check = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
    const barcode = `${base}${(10 - (check % 10)) % 10}`;
    const { id } = (await call(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto cupom ${tag()}`, barcode })]))[0];
    await call(a.admin, 'SELECT app.set_product_price($1, NULL, $2, NULL)', [id, 100]);
    await call(a.admin, 'SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
      productLookup: barcode, branchId: a.branch1.id, direction: 'in', quantity: 1000, reason: 'Teste do cupom',
    })]);
    if (category) await ownerPool.query('UPDATE product SET category_id = $2 WHERE id = $1', [id, category]);
    return id;
  };
  inside = await product(subcategory);
  outside = await product(null);
  session = uuidV7();
  const opened = await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened[0].status).toBe('applied');
});
afterAll(closePools);

describe('cadastro do cupom', () => {
  it('confere os dados e o código, que não repete nem com os cupons antigos', async () => {
    await expect(create(period({ name: 'Nome com vinte letra' }))).rejects.toSatisfy(hasCode('FA448'));
    await expect(create(period({ minTotal: 15 }))).rejects.toSatisfy(hasCode('FA455'));
    await expect(create(period({ discountKind: 'percent', discountValue: 100 }))).rejects.toSatisfy(hasCode('FA448'));
    await expect(create(period({ periodTotal: null }))).rejects.toSatisfy(hasCode('FA448'));
    await expect(create(period({ validTo: await today(-1), validFrom: await today(-3) }))).rejects.toSatisfy(hasCode('FA448'));
    await expect(create(byCode({ code: 'K1234567890' }))).rejects.toSatisfy(hasCode('FA448'));
    await expect(create(byCode({ origin: 'partner' }))).rejects.toSatisfy(hasCode('FA448'));
    await expect(create(period({ branchIds: [b.branch1.id] }))).rejects.toSatisfy(hasCode('FA004'));
    await expect(create(period(), operator)).rejects.toSatisfy(hasCode('FA002'));

    const code = `N${tag()}`;
    const id = await create(byCode({ code: ` ${code} ` }));
    expect(await row(id)).toMatchObject({ code: code.toUpperCase(), status: 'active', branches: [], departments: [] });
    await expect(create(byCode({ code }))).rejects.toSatisfy(hasCode('FA447'));
    // Encerrado, o código fica livre; o encerrado não volta.
    await status(id, 'end');
    await expect(status(id, 'resume')).rejects.toSatisfy(hasCode('FA006'));
    await status(await create(byCode({ code })), 'end');
    await call(a.admin, 'SELECT app.create_discount_rule($1::jsonb)', [JSON.stringify({
      name: 'Cupom antigo', kind: 'coupon', level: 'store_default', stacking: 'cumulative', coupon: code, percent: 5,
    })]);
    await expect(create(byCode({ code }))).rejects.toSatisfy(hasCode('FA447'));
  });

  it('cada rede vê os seus, e o código do cupom impresso só quem administra', async () => {
    const id = await create(period({ departmentIds: [department], branchIds: [a.branch1.id] }));
    expect(await row(id)).toMatchObject({ departments: [expect.any(String)], branches: [expect.any(String)], issued: 0, uses: 0 });
    expect((await list(b.admin)).rows.map((item) => item.id)).not.toContain(id);
    await expect(status(id, 'end', b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(list(operator)).rejects.toSatisfy(hasCode('FA002'));
    // As condições não mudam depois de criadas.
    await expect(ownerPool.query('UPDATE coupon_campaign SET discount_value = 20 WHERE id = $1', [id])).rejects.toThrow();
    await status(id, 'end');
  });

  it('o caixa sabe se há cupom por compras na loja dele', async () => {
    const flag = async (branch) => (await ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS d', [branch, a.terminal1.id])).rows[0].d.coupon_award;
    const only = await create(period({ branchIds: [a.branch2.id] }));
    expect([await flag(a.branch1.id), await flag(a.branch2.id)]).toEqual([false, true]);
    await status(only, 'pause');
    expect(await flag(a.branch2.id)).toBe(false);
    await status(only, 'end');
  });
});

describe('cupom por compras no período', () => {
  it('soma as compras dos departamentos participantes, entrega um por venda e recomeça', async () => {
    const id = await create(period({ departmentIds: [department] }));
    const customer = await newCustomer();
    const first = sale(customer, [[inside, 2], [outside, 5]]);
    expect(await award(id, first)).toEqual([]);
    expect((await pushSale(first)).status).toBe('applied');
    // R$ 200 de antes mais R$ 100 agora: ganhou.
    const second = sale(customer, [[inside, 1], [outside, 1]]);
    const [coupon] = await award(id, second);
    expect(coupon).toMatchObject({
      code: expect.stringMatching(/^K\d{10}$/), discount_kind: 'amount', discount_value: 15, min_total: 60, expires_on: await today(30),
      departments: [{ id: department }],
    });
    // Perguntar de novo (o caixa não ouviu a resposta) devolve o mesmo cupom, antes e depois de a venda subir.
    expect(await award(id, second)).toEqual([coupon]);
    await pushSale(second);
    expect(await award(id, second)).toEqual([coupon]);
    // A soma recomeça: a venda que deu o cupom não conta de novo.
    const third = sale(customer, [[inside, 2]]);
    expect(await award(id, third)).toEqual([]);
    await pushSale(third);
    expect(await award(id, sale(customer, [[inside, 1]]))).toHaveLength(1);
    // Outro cliente não soma com este.
    expect(await award(id, sale(await newCustomer(), [[inside, 2]]))).toEqual([]);
    expect(await row(id)).toMatchObject({ issued: 2, redeemed: 0 });
    await status(id, 'end');
  });

  it('devolução sai da soma, e a venda cancelada também', async () => {
    const id = await create(period());
    const customer = await newCustomer();
    const returned = sale(customer, [[inside, 2]]);
    const canceled = sale(customer, [[inside, 2]]);
    await pushSale(returned);
    await push([['sale_return', {
      id: uuidV7(), number: 900 + saleNumber, cash_session_id: session, sale_id: returned.id, operator_id: manager.id, authorized_by: null,
      reason: 'Cliente desistiu', destination: 'cash', returned_at: new Date().toISOString(),
      items: [{ id: uuidV7(), sale_item_id: returned.items[0].id, quantity: 1, amount: 100 }], total: 100,
    }]]);
    await pushSale(canceled);
    await cancel(canceled.id);
    // Sobraram R$ 100: com mais R$ 100 não chega; com R$ 200, chega.
    expect(await award(id, sale(customer, [[inside, 1]]))).toEqual([]);
    expect(await award(id, sale(customer, [[inside, 2]]))).toHaveLength(1);
    await status(id, 'end');
  });
});

describe('uso do cupom impresso', () => {
  /** Campanha nova com um cupom ganho. */
  const earned = async (change = {}) => {
    const id = await create(period(change));
    const customer = await newCustomer();
    const origin = sale(customer, [[inside, 3]]);
    const [coupon] = await award(id, origin);
    await pushSale(origin);
    return { id, origin, code: coupon.code };
  };

  it('quem tem o papel usa, uma vez só; a venda confirma sem alerta e o cancelamento devolve', async () => {
    const { id, code } = await earned({ departmentIds: [department] });
    // Sem cliente nenhum na venda: é de quem tem o papel.
    const held = await reserve(code.toLowerCase());
    expect(held).toMatchObject({ code, discount_value: 15, min_total: 60, departments: [{ id: department }] });
    await expect(reserve(code, null, a.terminal2)).rejects.toSatisfy(hasCode('FA457'));
    // O mesmo caixa lendo de novo (a venda se perdeu) troca a reserva.
    const again = await reserve(code);
    expect((await useOf(held.reservation_id)).status).toBe('released');

    const sold = sale(null, [[inside, 1, 15], [outside, 1]], again.reservation_id);
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await useOf(again.reservation_id)).toEqual({ status: 'confirmed', sale_id: sold.id, amount: 15 });
    expect(await alerts(sold.id)).toEqual([]);
    const item = (await ownerPool.query('SELECT discount::float AS d, coupon_discount::float AS c FROM sale_item WHERE id = $1', [sold.items[0].id])).rows[0];
    expect(item).toEqual({ d: 15, c: 15 });
    await expect(reserve(code, null, a.terminal2)).rejects.toSatisfy(hasCode('FA449'));
    expect(await row(id)).toMatchObject({ issued: 1, redeemed: 1, uses: 1, discount: 15, revenue: 185, commission: 0 });

    await cancel(sold.id);
    expect(await row(id)).toMatchObject({ redeemed: 0, uses: 0, discount: 0 });
    const back = await reserve(code, null, a.terminal2);
    await release(back.reservation_id);
    // Só o caixa que reservou libera.
    expect((await useOf(back.reservation_id)).status).toBe('reserved');
    await release(back.reservation_id, a.terminal2);
    expect((await useOf(back.reservation_id)).status).toBe('released');
    await status(id, 'end');
  });

  it('cupom impresso vale depois de a campanha encerrar, até a data do papel; cancelada a venda de origem, não vale', async () => {
    const kept = await earned();
    await status(kept.id, 'end');
    await release((await reserve(kept.code)).reservation_id);
    await ownerPool.query('ALTER TABLE coupon_issue DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query('UPDATE coupon_issue SET expires_on = app.local_today() - 1 WHERE code = $1', [kept.code]);
    } finally {
      await ownerPool.query('ALTER TABLE coupon_issue ENABLE TRIGGER block_immutable_columns');
    }
    await expect(reserve(kept.code)).rejects.toSatisfy(hasCode('FA450'));

    const dropped = await earned();
    await cancel(dropped.origin.id);
    await expect(reserve(dropped.code)).rejects.toSatisfy(hasCode('FA450'));
    expect(await row(dropped.id)).toMatchObject({ issued: 0 });
    await status(dropped.id, 'end');

    await expect(reserve('K0000000000')).rejects.toSatisfy(hasCode('FA832'));
    await expect(reserve('NADA')).rejects.toSatisfy(hasCode('FA832'));
  });

  it('reserva de mais de duas horas não segura o cupom, e a venda que chega com ela ainda vale', async () => {
    const { id, code } = await earned();
    const stale = await reserve(code);
    await ownerPool.query('ALTER TABLE coupon_use DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query("UPDATE coupon_use SET reserved_at = now() - interval '3 hours' WHERE id = $1", [stale.reservation_id]);
    } finally {
      await ownerPool.query('ALTER TABLE coupon_use ENABLE TRIGGER block_immutable_columns');
    }
    const other = await reserve(code, null, a.terminal2);
    // A venda do primeiro caixa subiu só agora: aconteceu, então é dela.
    const late = sale(null, [[inside, 1, 15]], stale.reservation_id);
    expect((await pushSale(late)).status).toBe('applied');
    expect(await useOf(stale.reservation_id)).toMatchObject({ status: 'confirmed', sale_id: late.id });
    expect((await useOf(other.reservation_id)).status).toBe('released');
    expect(await alerts(late.id)).toEqual([]);
    // Outra venda com a mesma reserva: vale, com o alerta.
    const repeated = sale(null, [[inside, 1, 15]], stale.reservation_id);
    expect((await pushSale(repeated)).status).toBe('applied');
    expect(await alerts(repeated.id)).toEqual([{ kind: 'coupon', detail: { problem: 'reservation', amount: 15, expected: null } }]);
    await status(id, 'end');
  });

  it('valor acima do cupom vira alerta; sem reserva a venda é recusada', async () => {
    const { id, code } = await earned({ departmentIds: [department] });
    const held = await reserve(code);
    // Desconto maior que o do cupom e em produto que participa só em parte.
    const tampered = sale(null, [[inside, 1, 20]], held.reservation_id);
    expect((await pushSale(tampered)).status).toBe('applied');
    expect(await alerts(tampered.id)).toEqual([{ kind: 'coupon', detail: { problem: 'amount', amount: 20, expected: 15 } }]);
    expect((await pushSale(sale(null, [[inside, 1, 15]]))).code).toBe('FA962');
    const above = sale(null, [[inside, 1, 15]], held.reservation_id);
    above.items[0].discount = 10;
    above.items[0].total = 90;
    expect((await pushSale(above)).code).toBe('FA962');
    await status(id, 'end');
  });

  it('vale só nas lojas participantes', async () => {
    const code = `L${tag()}`;
    const id = await create(byCode({ code, branchIds: [a.branch2.id] }));
    await expect(reserve(code)).rejects.toSatisfy(hasCode('FA451'));
    await release((await reserve(code, null, a.terminal2)).reservation_id, a.terminal2);
    await status(id, 'pause');
    await expect(reserve(code, null, a.terminal2)).rejects.toSatisfy(hasCode('FA450'));
    await status(id, 'end');
  });
});

describe('cupom do divulgador', () => {
  it('pede o cliente, vale uma vez para cada um e apura a comissão sem o devolvido', async () => {
    const code = `P${tag()}`;
    const id = await create(byCode({ origin: 'partner', code, partnerName: 'Divulgador de teste', commissionPercent: 5, oncePerCustomer: true, departmentIds: [department] }));
    const customer = await newCustomer();
    await expect(reserve(code)).rejects.toSatisfy(hasCode('FA452'));
    const held = await reserve(code, customer);
    await expect(reserve(code, customer, a.terminal2)).rejects.toSatisfy(hasCode('FA457'));
    // 10% sobre os R$ 200 que participam; os outros R$ 100 pagam cheio.
    const sold = sale(customer, [[inside, 2, 20], [outside, 1]], held.reservation_id);
    expect((await pushSale(sold)).status).toBe('applied');
    expect(await alerts(sold.id)).toEqual([]);
    await expect(reserve(code, customer)).rejects.toSatisfy(hasCode('FA453'));
    // Outro cliente usa o mesmo código.
    await release((await reserve(code, await newCustomer())).reservation_id);
    // Comissão de 5% sobre os R$ 180 pagos pelos participantes.
    expect(await row(id)).toMatchObject({ partner_name: 'DIVULGADOR DE TESTE', uses: 1, discount: 20, revenue: 280, commission: 9, issued: 0 });
    await push([['sale_return', {
      id: uuidV7(), number: 900 + saleNumber, cash_session_id: session, sale_id: sold.id, operator_id: manager.id, authorized_by: null,
      reason: 'Cliente desistiu', destination: 'cash', returned_at: new Date().toISOString(),
      items: [{ id: uuidV7(), sale_item_id: sold.items[0].id, quantity: 1, amount: 90 }], total: 90,
    }]]);
    expect(await row(id)).toMatchObject({ uses: 1, commission: 4.5 });
    await cancel(sold.id);
    expect(await row(id)).toMatchObject({ uses: 0, commission: 0 });
    await release((await reserve(code, customer)).reservation_id);
    await status(id, 'end');
    await expect(reserve(code, customer)).rejects.toSatisfy(hasCode('FA832'));
  });
});
