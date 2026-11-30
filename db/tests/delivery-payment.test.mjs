import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// D2: taxa de entrega como produto (sem estoque e sem alerta de preço), pagar na entrega (fora do
// esperado do caixa, a cobrar pelo Flow), forma da entrega e o orçamento levando a entrega ao caixa.
let a;
let b;
let product;
let fee;
let operator;
let clerk;
let session;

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
const iso = () => new Date().toISOString();

async function run(setup, fn) {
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
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);
const asTerminal = (fn, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), fn);
const asWorker = (fn) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"), fn);
let sequence = 0;
const push = (entries, terminal = a.terminal1) => asTerminal(async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results, terminal);
const codes = (results) => results.map((r) => [r.status, r.code]);
let saleNumber = 600000 + randomInt(90000);
const sale = (items, payments, overrides = {}) => {
  saleNumber += 1;
  const total = items.reduce((sum, i) => sum + i.total, 0);
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: iso(), fiscal_model: '65', items,
    payments: payments.map(([method, amount, change = 0]) => ({ id: uuidV7(), method, amount, change })),
    subtotal: total, discount_total: 0, total, ...overrides,
  };
};
const line = (p, price, overrides = {}) => ({ id: uuidV7(), line: 1, product_id: p.id, quantity: 1, unit_price: price, discount: 0, total: price, ...overrides });
const setFee = (productId, user = a.admin) => asUser(user, (c) => c.query('SELECT app.set_delivery_fee_product($1)', [productId]));
const deliveryOf = async (saleId) => (await ownerPool.query('SELECT * FROM sale_delivery WHERE sale_id = $1', [saleId])).rows[0];
const expected = async (s) => Object.fromEntries((await ownerPool.query('SELECT method, expected::float AS v FROM app.cash_expected($1)', [s])).rows.map((r) => [r.method, r.v]));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const newProduct = (price) => asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, price]);
    return { id: rows[0].id };
  });
  product = await newProduct(10);
  fee = await newProduct(5);
  const person = async (roleName) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${roleName} ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    const role = (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, roleName])).rows[0];
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [user.id, role.id]);
    return user;
  };
  operator = await person('Operador de caixa');
  clerk = await person('Balconista');
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 100 }]]);
});
afterAll(closePools);

describe('produto da taxa de entrega', () => {
  it('quem configura o Flow escolhe o produto do grupo; o caixa recebe nos dados da filial', async () => {
    await ownerPool.query("UPDATE sync_change SET deleted_at = now() WHERE entity = 'fiscal' AND branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
    await setFee(fee.id);
    const settings = await asUser(a.admin, async (c) => (await c.query('SELECT app.delivery_settings() AS s')).rows[0].s);
    expect(settings).toMatchObject({ fee_product_id: fee.id, fee_product_code: expect.any(Number) });
    const data = (await ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS d', [a.branch1.id, a.terminal1.id])).rows[0].d;
    expect(data.delivery_fee_product_id).toBe(fee.id);
    expect((await ownerPool.query("SELECT count(*)::int AS n FROM sync_change WHERE entity = 'fiscal' AND branch_id = $1 AND deleted_at IS NULL", [a.branch1.id])).rows[0].n).toBe(1);
    // Trocar mantém uma configuração só; tirar deixa sem produto.
    await setFee(null);
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT app.delivery_settings() AS s')).rows[0].s)).toEqual({ fee_product_id: null, fee_product_code: null, fee_product_name: null });
    await setFee(fee.id);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM delivery_setting WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id])).rows[0].n).toBe(1);
    // Outro grupo ou sem a permissão: não.
    await expect(setFee(fee.id, b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(setFee(fee.id, operator)).rejects.toSatisfy(hasCode('FA002'));
    expect((await ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS d', [b.branch1.id, b.terminal1.id])).rows[0].d.delivery_fee_product_id).toBeNull();
  });

  it('a taxa entra como item sem baixar estoque e sem alerta de preço; o outro produto segue as regras', async () => {
    const sold = sale([line(product, 12), line(fee, 7.5, { line: 2 })], [['pix', 19.5]]);
    expect(codes(await push([['sale', sold]]))).toEqual([['applied', null]]);
    const moves = (await ownerPool.query(
      'SELECT i.product_id, count(m.id)::int AS n FROM sale_item i LEFT JOIN stock_movement m ON m.sale_item_id = i.id WHERE i.sale_id = $1 GROUP BY i.product_id', [sold.id],
    )).rows;
    expect(Object.fromEntries(moves.map((r) => [r.product_id, r.n]))).toEqual({ [product.id]: 1, [fee.id]: 0 });
    const alerts = (await ownerPool.query('SELECT i.product_id, a.kind FROM sale_alert a JOIN sale_item i ON i.id = a.sale_item_id WHERE a.sale_id = $1', [sold.id])).rows;
    expect(alerts.filter((x) => x.kind === 'price_divergence').map((x) => x.product_id)).toEqual([product.id]);
    expect(alerts.some((x) => x.product_id === fee.id)).toBe(false);
  });
});

describe('pagar na entrega', () => {
  it('os pagamentos ficam com o entregador: fora do esperado do caixa e a cobrar pelo Flow', async () => {
    const before = await expected(session);
    const sold = sale([line(product, 10), line(fee, 5, { line: 2 })], [['cash', 10], ['credit_card', 5]]);
    expect(codes(await push([['sale', sold], ['sale_delivery', {
      sale_id: sold.id, address: 'Rua das Flores, 10', reference: ' Portão azul ', mode: 'express', fee: '5.00', fee_source: 'flow',
      payment_on_delivery: true, change_for: '50.00',
    }]]))).toEqual([['applied', null], ['applied', null]]);
    expect(await deliveryOf(sold.id)).toMatchObject({
      mode: 'express', scheduled_for: null, fee: '5.00', fee_source: 'flow', payment_on_delivery: true, change_for: '50.00', reference: 'Portão azul',
    });
    expect((await ownerPool.query('SELECT method, on_delivery FROM sale_payment WHERE sale_id = $1 ORDER BY method', [sold.id])).rows)
      .toEqual([{ method: 'cash', on_delivery: true }, { method: 'credit_card', on_delivery: true }]);
    // O troco que o entregador levou (R$ 50 para R$ 10 em dinheiro) sai do turno da venda.
    expect(await expected(session)).toEqual({ ...before, cash: before.cash - 40 });
    // O Flow recebe que não está paga e quanto cobrar.
    await ownerPool.query('UPDATE branch_flow_key SET deleted_at = now() WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
    await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'flw_d2']));
    const deliveryId = (await deliveryOf(sold.id)).id;
    const claimed = (await asWorker(async (c) => (await c.query('SELECT * FROM app.flow_delivery_claim(100)')).rows)).find((r) => r.out_id === deliveryId);
    expect(claimed.out_payload).toMatchObject({ paid: false, amount_to_collect: '15.00' });
  });

  it('pago na hora: entra no caixa como sempre; agendada precisa da hora; troco menor que o dinheiro é recusado', async () => {
    const before = await expected(session);
    const paid = sale([line(product, 10)], [['pix', 10]]);
    await push([['sale', paid], ['sale_delivery', { sale_id: paid.id, address: 'Rua A, 1', mode: 'scheduled', scheduled_for: '2026-12-01T14:00:00-03:00' }]]);
    expect(await deliveryOf(paid.id)).toMatchObject({ mode: 'scheduled', payment_on_delivery: false, fee: '0.00' });
    expect(new Date((await deliveryOf(paid.id)).scheduled_for).toISOString()).toBe('2026-12-01T17:00:00.000Z');
    expect((await expected(session)).pix).toBe(before.pix + 10);
    // Entrega de PDV antigo (sem os campos novos): continua valendo.
    const old = sale([line(product, 10)], [['cash', 10]]);
    expect(codes(await push([['sale', old], ['sale_delivery', { sale_id: old.id, address: 'Rua B, 2', contact_name: 'Joana', phone: '41999990000', note: null }]])))
      .toEqual([['applied', null], ['applied', null]]);
    expect(await deliveryOf(old.id)).toMatchObject({ mode: 'normal', payment_on_delivery: false });

    const bad = [
      { address: 'Rua C, 3', mode: 'scheduled' },
      { address: 'Rua C, 3', mode: 'normal', scheduled_for: '2026-12-01T14:00:00-03:00' },
      { address: 'Rua C, 3', mode: 'voando' },
      { address: 'Rua C, 3', fee: '-1' },
      { address: 'Rua C, 3', fee_source: 'chute' },
      { address: 'Rua C, 3', payment_on_delivery: 'sim' },
      { address: 'Rua C, 3', payment_on_delivery: true, change_for: '5.00' },
      { address: 'Rua C, 3', reference: 'x'.repeat(201) },
    ];
    for (const extra of bad) {
      const s = sale([line(product, 10)], [['cash', 10]]);
      expect(codes(await push([['sale', s], ['sale_delivery', { sale_id: s.id, ...extra }]]))).toEqual([['applied', null], ['conflict', 'FA665']]);
    }
  });
});

describe('orçamento com entrega', () => {
  let number = 300000 + randomInt(90000);
  const quote = () => {
    number += 1;
    return {
      id: uuidV7(), number, seller_id: clerk.id, customer_id: null, card_number: null, quoted_at: iso(),
      items: [line(product, 10)], subtotal: 10, discount_total: 0, total: 10,
    };
  };
  const delivery = {
    address: 'Rua das Flores, 10', contact_name: 'Joana', phone: '(41) 99999-0000', mode: 'normal', fee: '6.50', fee_source: 'manual',
    payment_on_delivery: true, payments: [{ method: 'cash', amount: '10.00' }, { method: 'pix', amount: '6.50' }], change_for: '20',
  };

  it('a entrega vai junto e o caixa recebe ao puxar o orçamento; sem dados, sai', async () => {
    const q = quote();
    expect(codes(await push([['quote', q], ['quote_delivery', { quote_id: q.id, delivery }]]))).toEqual([['applied', null], ['applied', null]]);
    const pulled = await asTerminal(async (c) => (await c.query('SELECT app.pdv_quote($1) AS q', [(await ownerPool.query('SELECT code FROM quote WHERE id = $1', [q.id])).rows[0].code])).rows[0].q);
    expect(pulled.delivery).toEqual({
      address: 'Rua das Flores, 10', contact_name: 'Joana', phone: '41999990000', mode: 'normal', fee: 6.5, fee_source: 'manual',
      payment_on_delivery: true, payments: [{ method: 'cash', amount: 10 }, { method: 'pix', amount: 6.5 }], change_for: 20,
    });
    expect(codes(await push([['quote_delivery', { quote_id: q.id, delivery: null }]]))).toEqual([['applied', null]]);
    expect((await ownerPool.query('SELECT delivery FROM quote WHERE id = $1', [q.id])).rows[0].delivery).toBeNull();
  });

  it('de outro terminal, fora do formato ou orçamento fechado', async () => {
    const q = quote();
    await push([['quote', q]]);
    expect(codes(await push([['quote_delivery', { quote_id: q.id, delivery }]], a.terminal2))).toEqual([['conflict', 'FA665']]);
    expect(codes(await push([['quote_delivery', { quote_id: 'x', delivery }]]))).toEqual([['conflict', 'FA665']]);
    for (const extra of [{ payments: [{ method: 'agreement', amount: '10' }] }, { payments: [{ method: 'cash', amount: '0' }] }, { change_for: '5' }, { address: 'R' }]) {
      expect(codes(await push([['quote_delivery', { quote_id: q.id, delivery: { ...delivery, ...extra } }]]))).toEqual([['conflict', 'FA665']]);
    }
    await ownerPool.query("UPDATE quote SET status = 'cancelled' WHERE id = $1", [q.id]);
    expect(codes(await push([['quote_delivery', { quote_id: q.id, delivery }]]))).toEqual([['applied', null]]);
    expect((await ownerPool.query('SELECT delivery FROM quote WHERE id = $1', [q.id])).rows[0].delivery).toBeNull();
  });
});

describe('chave do Flow para a taxa de entrega', () => {
  it('o caixa usa a chave da própria filial; recusada pelo Flow ou sem chave, vem vazia', async () => {
    const keyOf = (terminal) => asTerminal(async (c) => (await c.query('SELECT * FROM app.pdv_flow_key()')).rows[0], terminal);
    await ownerPool.query('UPDATE branch_flow_key SET deleted_at = now() WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
    expect(await keyOf(a.terminal1)).toEqual({ branch_id: a.branch1.id, encrypted_key: null });
    await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'flw_taxa']));
    expect((await keyOf(a.terminal1)).encrypted_key).toBeInstanceOf(Buffer);
    expect((await keyOf(a.terminal2)).encrypted_key).toBeNull();
    await ownerPool.query("UPDATE branch_flow_key SET refused_until = now() + interval '1 hour' WHERE branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
    expect((await keyOf(a.terminal1)).encrypted_key).toBeNull();
    await expect(asUser(a.admin, (c) => c.query('SELECT * FROM app.pdv_flow_key()'))).rejects.toSatisfy(hasCode('FA306'));
  });
});
