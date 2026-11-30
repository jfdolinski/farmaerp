import { randomBytes, randomInt, randomUUID } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// D3: baixa da venda paga na entrega (iniciar com a central, concluir pela sincronização), o troco
// que o entregador leva (sai do turno da venda e volta no da baixa) e a lista de entregas do caixa.
let a;
let b;
let product;
let operator;
let caixa2;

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
const asTerminal = (terminal, fn) => run((c) => setTerminal(c, terminal.id), fn);
let sequence = 0;
const push = (terminal, entries) => asTerminal(terminal, async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
const codes = (results) => results.map((r) => [r.status, r.code]);
const openSession = async (terminal, float = 100) => {
  const id = uuidV7();
  expect(codes(await push(terminal, [['cash_session_open', { id, operator_id: operator.id, opened_at: iso(), opening_float: float }]]))).toEqual([['applied', null]]);
  return id;
};
const closeSession = (terminal, id) => push(terminal, [['cash_session_close', { cash_session_id: id, closed_by: operator.id, closed_at: iso(), counts: { cash: 0, credit_card: 0, debit_card: 0, pix: 0 }, note: null }]]);
let saleNumber = 500000 + randomInt(90000);
/** Venda de R$ 23 paga na entrega (dinheiro), troco para R$ 100: o entregador leva R$ 77. */
async function deliverySale(terminal, session, { cash = 23, card = 0, changeFor = '100.00' } = {}) {
  saleNumber += 1;
  const total = cash + card;
  const payments = [
    ...(cash ? [{ id: uuidV7(), method: 'cash', amount: cash }] : []),
    ...(card ? [{ id: uuidV7(), method: 'credit_card', amount: card }] : []),
  ];
  const sale = {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: iso(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: total, discount: 0, total }],
    payments, subtotal: total, discount_total: 0, total,
  };
  expect(codes(await push(terminal, [['sale', sale], ['sale_delivery', {
    sale_id: sale.id, address: 'Rua das Flores, 10', payment_on_delivery: true, change_for: cash ? changeFor : null,
  }]]))).toEqual([['applied', null], ['applied', null]]);
  return { sale, id: (await ownerPool.query('SELECT id FROM sale_delivery WHERE sale_id = $1', [sale.id])).rows[0].id };
}
const expected = async (s) => Object.fromEntries((await ownerPool.query('SELECT method, expected::float AS v FROM app.cash_expected($1)', [s])).rows.map((r) => [r.method, r.v]));
const claim = (terminal, deliveryId, session) =>
  asTerminal(terminal, async (c) => (await c.query('SELECT app.pdv_delivery_claim($1, $2) AS r', [deliveryId, session])).rows[0].r);
const settle = (terminal, deliveryId, session, receipts) => push(terminal, [['delivery_settlement', {
  sale_delivery_id: deliveryId, cash_session_id: session, operator_id: operator.id, settled_at: iso(), receipts,
}]]);
const list = async (terminal) => asTerminal(terminal, async (c) => (await c.query('SELECT app.pdv_deliveries() AS r')).rows[0].r);
const row = async (id) => (await ownerPool.query('SELECT * FROM sale_delivery WHERE id = $1', [id])).rows[0];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  product = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id };
  });
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  for (const branch of [a.branch1, a.branch2]) await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, branch.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  // Segundo caixa da mesma loja.
  caixa2 = (await ownerPool.query(
    "INSERT INTO terminal (branch_id, name, profile, status, public_key) VALUES ($1, 'Caixa 2', 'cashier', 'active', $2) RETURNING *",
    [a.branch1.id, `chave-${randomUUID()}`],
  )).rows[0];
});
afterAll(closePools);

describe('baixa no turno da venda', () => {
  it('o troco sai com o entregador; como combinado, o valor e o troco voltam no mesmo turno', async () => {
    const session = await openSession(a.terminal1);
    const start = await expected(session);
    const d = await deliverySale(a.terminal1, session);
    // R$ 77 de troco com o entregador; os R$ 23 não estão na gaveta.
    expect(await expected(session)).toEqual({ ...start, cash: start.cash - 77 });
    const listed = (await list(a.terminal1)).deliveries.find((x) => x.id === d.id);
    expect(listed).toMatchObject({ payment_on_delivery: true, due: 23, change_out: 77, change_for: 100, settled_at: null, sale_session_open: true });
    expect(listed.planned).toEqual([{ method: 'cash', amount: 23 }]);
    // Sem iniciar, o turno da venda conclui direto.
    expect(codes(await settle(a.terminal1, d.id, session, [{ method: 'cash', amount: '23.00' }]))).toEqual([['applied', null]]);
    expect(await expected(session)).toEqual({ ...start, cash: start.cash + 23 });
    expect(await row(d.id)).toMatchObject({ settle_session_id: session, settled_by: operator.id });
    // Mandada de novo: não repete.
    expect(codes(await settle(a.terminal1, d.id, session, [{ method: 'cash', amount: '23.00' }]))).toEqual([['applied', null]]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM delivery_receipt WHERE sale_delivery_id = $1', [d.id])).rows[0].n).toBe(1);
    expect((await list(a.terminal1)).deliveries.find((x) => x.id === d.id)).toMatchObject({ receipts: [{ method: 'cash', amount: 23 }] });
  });

  it('o cliente pagou diferente: o recebido muda de forma, mas soma o combinado', async () => {
    const session = await openSession(a.terminal1);
    const start = await expected(session);
    const d = await deliverySale(a.terminal1, session, { cash: 20, card: 10, changeFor: '50.00' });
    // O troco é só sobre o dinheiro: R$ 50 para R$ 20.
    expect((await list(a.terminal1)).deliveries.find((x) => x.id === d.id)).toMatchObject({ due: 30, change_out: 30 });
    expect(codes(await settle(a.terminal1, d.id, session, [{ method: 'cash', amount: '25.00' }]))).toEqual([['conflict', 'FA689']]);
    expect(codes(await settle(a.terminal1, d.id, session, [{ method: 'pix', amount: '30.00' }]))).toEqual([['applied', null]]);
    // Troco de R$ 30 saiu e voltou; entraram R$ 30 em PIX (nada em dinheiro nem cartão).
    expect(await expected(session)).toEqual({ ...start, pix: start.pix + 30 });
  });
});

describe('baixa em outro turno', () => {
  it('turno fechado: o troco fica como saída dele; outro caixa inicia, conclui e recebe o troco de volta', async () => {
    const s1 = await openSession(a.terminal1);
    const start1 = await expected(s1);
    const d = await deliverySale(a.terminal1, s1);
    const s2 = await openSession(caixa2);
    const start2 = await expected(s2);
    // Com o turno da venda aberto, o outro caixa não pega.
    await expect(claim(caixa2, d.id, s2)).rejects.toSatisfy(hasCode('FA685'));
    expect(codes(await settle(caixa2, d.id, s2, [{ method: 'cash', amount: '23.00' }]))).toEqual([['conflict', 'FA685']]);
    expect(codes(await closeSession(a.terminal1, s1))).toEqual([['applied', null]]);
    expect(await expected(s1)).toEqual({ ...start1, cash: start1.cash - 77 });
    // Fechado: qualquer caixa da loja inicia; presa ao caixa 2, o caixa 1 (outro turno) não pega mais.
    expect(await claim(caixa2, d.id, s2)).toMatchObject({ id: d.id, settle_session_id: s2, due: 23, change_out: 77 });
    expect(await claim(caixa2, d.id, s2)).toMatchObject({ settle_session_id: s2 });
    // Só iniciada: o troco ainda não voltou.
    expect(await expected(s2)).toEqual(start2);
    const s3 = await openSession(a.terminal1);
    await expect(claim(a.terminal1, d.id, s3)).rejects.toSatisfy(hasCode('FA685'));
    expect(codes(await settle(a.terminal1, d.id, s3, [{ method: 'cash', amount: '23.00' }]))).toEqual([['conflict', 'FA685']]);
    expect((await list(caixa2)).deliveries.find((x) => x.id === d.id)).toMatchObject({ settle_session_id: s2, settle_terminal: 'Caixa 2', sale_session_open: false });
    expect(codes(await settle(caixa2, d.id, s2, [{ method: 'cash', amount: '23.00' }]))).toEqual([['applied', null]]);
    expect(await expected(s2)).toEqual({ ...start2, cash: start2.cash + 77 + 23 });
    // Baixada: não inicia de novo; outro turno não conclui.
    await expect(claim(caixa2, d.id, s2)).rejects.toSatisfy(hasCode('FA687'));
    expect(codes(await settle(a.terminal1, d.id, s3, [{ method: 'cash', amount: '23.00' }]))).toEqual([['conflict', 'FA687']]);
  });

  it('turno fechado, de outro terminal, de outra loja, entrega paga na loja ou recebido fora do formato', async () => {
    const s1 = await openSession(a.terminal1);
    const d = await deliverySale(a.terminal1, s1);
    const closed = await openSession(caixa2);
    expect(codes(await closeSession(caixa2, closed))).toEqual([['applied', null]]);
    await expect(claim(caixa2, d.id, closed)).rejects.toSatisfy(hasCode('FA686'));
    await expect(claim(caixa2, d.id, s1)).rejects.toSatisfy(hasCode('FA686'));
    const other = await openSession(a.terminal2);
    await expect(claim(a.terminal2, d.id, other)).rejects.toSatisfy(hasCode('FA006'));
    // Paga na loja: não tem baixa.
    saleNumber += 1;
    const paid = { id: uuidV7(), number: saleNumber, cash_session_id: s1, operator_id: operator.id, customer_id: null, seller_id: null, quote_id: null,
      sold_at: iso(), fiscal_model: '65', items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
      payments: [{ id: uuidV7(), method: 'pix', amount: 10 }], subtotal: 10, discount_total: 0, total: 10 };
    await push(a.terminal1, [['sale', paid], ['sale_delivery', { sale_id: paid.id, address: 'Rua A, 1' }]]);
    const paidId = (await ownerPool.query('SELECT id FROM sale_delivery WHERE sale_id = $1', [paid.id])).rows[0].id;
    // Paga na loja: nada a receber.
    expect((await list(a.terminal1)).deliveries.find((x) => x.id === paidId)).toMatchObject({ payment_on_delivery: false, due: 0, change_out: 0 });
    await expect(claim(a.terminal1, paidId, s1)).rejects.toSatisfy(hasCode('FA006'));
    expect(codes(await settle(a.terminal1, paidId, s1, [{ method: 'pix', amount: '10.00' }]))).toEqual([['conflict', 'FA688']]);
    for (const receipts of [[], [{ method: 'agreement', amount: '23' }], [{ method: 'cash', amount: '0' }], [{ method: 'cash', amount: 'vinte' }]]) {
      expect(codes(await settle(a.terminal1, d.id, s1, receipts))).toEqual([['conflict', 'FA688']]);
    }
    expect(codes(await push(a.terminal1, [['delivery_settlement', { sale_delivery_id: d.id, cash_session_id: s1, operator_id: b.admin.id, settled_at: iso(), receipts: [{ method: 'cash', amount: '23' }] }]])))
      .toEqual([['conflict', 'FA688']]);
  });
});

describe('lista do caixa', () => {
  it('mostra as que esperam baixa e as do dia, da própria loja; a venda mostra a baixa', async () => {
    const s = await openSession(a.terminal1);
    const d = await deliverySale(a.terminal1, s);
    const mine = await list(a.terminal1);
    expect(mine.deliveries.some((x) => x.id === d.id)).toBe(true);
    expect(mine.flow_orders).toEqual([]);
    expect((await list(a.terminal2)).deliveries.some((x) => x.id === d.id)).toBe(false);
    await settle(a.terminal1, d.id, s, [{ method: 'cash', amount: '23.00' }]);
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS d', [d.sale.id])).rows[0].d);
    expect(detail).toMatchObject({ payment_on_delivery: true, due: 23, receipts: [{ method: 'cash', amount: 23 }] });
    expect(detail.settled_at).not.toBeNull();
    // Fora do terminal: recusa.
    await expect(asUser(a.admin, (c) => c.query('SELECT app.pdv_deliveries()'))).rejects.toSatisfy(hasCode('FA306'));
  });
});
