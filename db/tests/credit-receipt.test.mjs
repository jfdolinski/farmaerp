import { randomBytes, randomInt } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Recebimento do crediário por produto (pedido de 21/12): pagamento parcial com o mesmo percentual em
// tudo, vencimento na próxima data, retirada de multa e juros, desconto e arredondamento.

let a;
let b;
let operator;
let manager;
let editor;
let cashier;
let supervisor;
let session;
let productId;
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
const call = (user, sql, params = []) => committed((c) => setUser(c, user.id), (c) => c.query(sql, params).then((r) => r.rows));
const atTerminal = (sql, params = [], terminal = a.terminal1) =>
  committed((c) => setTerminal(c, terminal.id), (c) => c.query(sql, params).then((r) => r.rows));

let sequence = 0;
async function push(entries) {
  const items = entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence, kind, payload };
  });
  return (await atTerminal('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(items)]))[0].r.results;
}

const day = (offset) => (new Date(Date.now() - 3 * 3600000 + offset * 86400000)).toISOString().slice(0, 10);
const newCustomer = async () => (await call(a.admin, 'SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({
  personType: 'individual', document: cpf(), name: `Cliente reparcelamento ${tag()}`,
})]))[0].id;
const openAccount = async (customerId, limit = 1000) =>
  (await call(manager, 'SELECT app.open_credit_account($1, $2, $3, $4) AS id', [customerId, a.branch1.id, limit, null]))[0].id;
const states = async (accountId) => (await ownerPool.query('SELECT app.credit_states_by_line($1) AS s', [accountId])).rows[0].s;
const detail = async (customerId, user = editor) => (await call(user, 'SELECT app.credit_account_detail($1) AS d', [customerId]))[0].d;
const installmentsOf = async (saleId) => (await ownerPool.query(
  'SELECT id, number, amount::float AS amount, due_date::text FROM credit_installment WHERE sale_id = $1 ORDER BY number', [saleId],
)).rows;

let saleNumber = 0;
/** Venda no crediário: valor de cada produto e as parcelas ([due_date, amount]). */
async function creditSale(customerId, products, parts) {
  saleNumber += 1;
  const total = products.reduce((sum, amount) => sum + Math.round(amount * 100), 0) / 100;
  const installments = parts.map(([dueDate, amount], i) => ({ number: i + 1, due_date: dueDate, amount }));
  const payload = {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: customerId,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: products.map((amount, i) => ({
      id: uuidV7(), line: i + 1, product_id: productId, barcode_id: null, quantity: 1, unit_price: amount, discount: 0, total: amount, batch_id: null,
    })),
    payments: [{ id: uuidV7(), method: 'store_credit', amount: total, installments }], subtotal: total, discount_total: 0, total,
  };
  const [result] = await push([['sale', payload]]);
  expect(result.status).toBe('applied');
  return payload;
}
/** Parcela vencida há [days] dias (direto no banco, só para o teste). */
const overdue = (installmentId, days) => ownerPool.query('UPDATE credit_installment SET due_date = $2 WHERE id = $1', [installmentId, day(-days)]);
const receive = (customerId, amount, extra = {}) => ({
  id: uuidV7(), cash_session_id: session, customer_id: customerId, received_by: operator.id,
  received_at: new Date().toISOString(), method: 'cash', amount, ...extra,
});

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, roleId) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, roleId, a.branch1.id]);
    return user;
  };
  operator = await person(`Operador ${tag()}`, await roleOf('OPERADOR DE CAIXA'));
  manager = await person(`Gerente ${tag()}`, await roleOf('GERENTE'));
  // Perfil com as permissões novas (nenhum perfil padrão recebe).
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Crediário ${tag()}`])).rows[0].id;
  await ownerPool.query(
    'INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)',
    [role, ['credit.view', 'credit.change_due', 'credit.renegotiate', 'credit.debit', 'sales.sell']],
  );
  editor = await person(`Crediarista ${tag()}`, role);

  // Quem recebe com limites baixos e quem libera (nenhum perfil padrão recebe estes limites).
  const limited = async (name, percent, amount, rounding, permissions) => {
    const id = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0].id;
    await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [id, ['sales.sell', ...permissions]]);
    await ownerPool.query(
      `INSERT INTO role_limit (economic_group_id, role_id, limit_type_id, value)
       SELECT $5, $1, t.id, v.value FROM (VALUES ('credit_discount_percent', $2::numeric), ('credit_discount_amount', $3::numeric), ('credit_rounding', $4::numeric)) v(code, value)
         JOIN limit_type t ON t.code = v.code`,
      [id, percent, amount, rounding, a.group.id],
    );
    return person(`${name} ${tag()}`, id);
  };
  cashier = await limited('Caixa com limite', 10, 5, 0.5, []);
  supervisor = await limited('Quem libera', 50, 100, 5, ['credit.waive_charges']);

  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const check = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  const barcode = `${base}${(10 - (check % 10)) % 10}`;
  productId = (await call(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode })]))[0].id;
  await call(a.admin, 'SELECT app.set_product_price($1, NULL, $2, NULL)', [productId, 10]);
  await call(a.admin, 'SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
    productLookup: barcode, branchId: a.branch1.id, direction: 'in', quantity: 1000, reason: 'Teste do crediário',
  })]);
  session = uuidV7();
  const [opened] = await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened.status).toBe('applied');
});
afterAll(closePools);

const at = (offset) => new Date(Date.now() + offset * 86400000).toISOString();
/** Recebimento novo: [lines] são [parcela, linha] (sem linha, a parcela inteira). */
const receipt = (customerId, lines, amount, extra = {}) => ({
  id: uuidV7(), cash_session_id: session, customer_id: customerId, received_by: operator.id, received_at: at(0),
  lines: lines.map(([installment_id, line]) => (line ? { installment_id, line } : { installment_id })),
  waive_fee: false, waive_interest: false, discount: 0, rounding: 0, expected_total: amount,
  payments: [{ id: uuidV7(), method: 'cash', amount }], ...extra,
});
const pushReceipt = async (payload) => (await push([['credit_receipt', payload]]))[0];
const apply = async (payload) => {
  const result = await pushReceipt(payload);
  expect(result, JSON.stringify(result)).toMatchObject({ status: 'applied' });
  return payload.id;
};
const headerOf = async (id) => (await ownerPool.query('SELECT * FROM credit_receipt WHERE id = $1', [id])).rows[0];
const allocationsOf = async (installmentId) => (await ownerPool.query(
  `SELECT COALESCE(al.abatement, p.method, 'operation') AS source, al.fee::float, al.interest::float, al.principal::float, al.line_principal
     FROM credit_allocation al LEFT JOIN credit_payment p ON p.id = al.payment_id WHERE al.installment_id = $1 ORDER BY al.id`, [installmentId],
)).rows;
const alertsOf = async (receiptId) => (await ownerPool.query(
  "SELECT kind, detail FROM cash_alert WHERE detail ->> 'credit_receipt_id' = $1 ORDER BY id", [receiptId],
)).rows;
const releasesOf = async (receiptId) => (await ownerPool.query(
  `SELECT r.action, t.code, r.released_by, r.value::float, r.requester_limit::float, r.reason
     FROM supervisor_release r LEFT JOIN limit_type t ON t.id = r.limit_type_id WHERE r.reference_id = $1 ORDER BY r.value, t.code`, [receiptId],
)).rows;
const nextDue = async (accountId, offset) => (await ownerPool.query(
  'SELECT app.credit_next_due(app.credit_terms(a), $2::date)::text AS d FROM credit_account a WHERE id = $1', [accountId, day(offset)],
)).rows[0].d;
const position = async (state, date) => (await ownerPool.query(
  'SELECT app.credit_position($1::jsonb, $2::date, app.credit_policy_json($3)) AS p', [state, date, a.branch1.id],
)).rows[0].p;
const moveDue = (id, offset) => ownerPool.query('UPDATE credit_installment SET due_date = $2 WHERE id = $1', [id, day(offset)]);
/** Cliente com uma parcela vencida há [days] dias, com os produtos informados. */
async function lateDebt(products, days = 30) {
  const customerId = await newCustomer();
  const accountId = await openAccount(customerId, 5000);
  const total = products.reduce((sum, amount) => sum + Math.round(amount * 100), 0) / 100;
  const sale = await creditSale(customerId, products, [[day(5), total]]);
  const [{ id }] = await installmentsOf(sale.id);
  await overdue(id, days);
  return { customerId, accountId, sale, saleId: sale.id, id };
}
/** Em toda parcela: a soma dos produtos em aberto é o valor em aberto, e nenhum produto fica negativo. */
async function invariants(accountId) {
  for (const state of await states(accountId)) {
    expect(state.lines.reduce((sum, l) => sum + Math.round(l.open * 100), 0)).toBe(Math.round(state.principal_open * 100));
    expect(state.lines.reduce((sum, l) => sum + Math.round(l.amount * 100), 0)).toBe(Math.round(state.amount * 100));
    for (const line of state.lines) {
      expect(line.open).toBeGreaterThanOrEqual(0);
      expect(line.open).toBeLessThanOrEqual(line.amount);
    }
  }
  const { rows } = await ownerPool.query(
    `SELECT count(*)::int AS n FROM credit_allocation al JOIN credit_installment i ON i.id = al.installment_id
      WHERE i.account_id = $1 AND al.principal <> (SELECT COALESCE(sum(l.value::numeric), 0) FROM jsonb_each_text(al.line_principal) l)`, [accountId],
  );
  expect(rows[0].n).toBe(0);
}

describe('recebimento por produto', () => {
  it('200 de 205: o mesmo percentual em cada produto e o vencimento na próxima data', async () => {
    const { customerId, accountId, id, saleId } = await lateDebt([100, 105], 0);
    const receiptId = await apply(receipt(customerId, [[id, 1], [id, 2]], 200, { expected_total: 205 }));
    const due = await nextDue(accountId, 0);
    expect(await states(accountId)).toEqual([expect.objectContaining({
      id, due_date: due, principal_open: 5, fee_open: 0, interest_open: 0,
      lines: [{ line: 1, amount: 100, open: 2.43 }, { line: 2, amount: 105, open: 2.57 }],
    })]);
    await invariants(accountId);
    expect(await headerOf(receiptId)).toMatchObject({ total: '205.00', paid: '200.00', discount: '0.00', excess: '0.00', received_by: operator.id });
    expect(await alertsOf(receiptId)).toEqual([]);
    const info = await detail(customerId);
    expect(info.events[0]).toMatchObject({
      kind: 'due_date', changed_by_name: operator.name, reason: 'Pagamento parcial no caixa',
      detail: { sale_id: saleId, number: 1, old_due_date: day(0), new_due_date: due, receipt_id: receiptId },
    });
    expect(info.receipts).toEqual([expect.objectContaining({ id: receiptId, total: 205, paid: 200, received_by_name: operator.name })]);
    expect(info.payments[0]).toMatchObject({ receipt_id: receiptId, amount: 200 });
  });

  it('o mesmo recebimento de novo não faz nada; o mesmo pagamento em outro recebimento é recusado', async () => {
    const { customerId, accountId, id } = await lateDebt([100], 0);
    const payload = receipt(customerId, [[id]], 60, { expected_total: 100 });
    await apply(payload);
    const before = await states(accountId);
    await apply(payload);
    expect(await states(accountId)).toEqual(before);
    expect(await pushReceipt({ ...payload, id: uuidV7() })).toMatchObject({ status: 'conflict', code: 'FA963' });
  });

  it('várias formas baixam o mesmo que uma só, e o dinheiro do caixa é a soma delas', async () => {
    const one = await lateDebt([33.33, 66.67, 10.01]);
    const many = await lateDebt([33.33, 66.67, 10.01]);
    const cash = async () => Number((await ownerPool.query("SELECT expected AS v FROM app.cash_expected($1) WHERE method = 'cash'", [session])).rows[0].v);
    const before = await cash();
    await apply(receipt(one.customerId, [[one.id]], 90.01, { expected_total: 113.31 }));
    const id = await apply(receipt(many.customerId, [[many.id]], 90.01, {
      expected_total: 113.31,
      payments: [
        { id: uuidV7(), method: 'pix', amount: 1.13 }, { id: uuidV7(), method: 'credit_card', amount: 50, card_brand: 'VISA' },
        { id: uuidV7(), method: 'cash', amount: 38.88 },
      ],
    }));
    const clean = (list) => list.map(({ id: _id, sale_id: _sale, ...rest }) => rest);
    expect(clean(await states(many.accountId))).toEqual(clean(await states(one.accountId)));
    await invariants(many.accountId);
    const { rows } = await ownerPool.query('SELECT method, amount::float, excess::float FROM credit_payment WHERE receipt_id = $1 ORDER BY id', [id]);
    expect(rows).toEqual([
      { method: 'pix', amount: 1.13, excess: 0 }, { method: 'credit_card', amount: 50, excess: 0 }, { method: 'cash', amount: 38.88, excess: 0 },
    ]);
    expect((await cash()) - before).toBeCloseTo(90.01 + 38.88, 2);
  });

  it('dois parciais seguidos: a multa que sobrou é cobrada antes do vencimento novo e não há segunda multa', async () => {
    const { customerId, accountId, id } = await lateDebt([120, 80]);
    await apply(receipt(customerId, [[id]], 103, { expected_total: 206 }));
    expect(await states(accountId)).toEqual([expect.objectContaining({
      principal_open: 100, fee_base: 0, fee_paid: 0, fee_open: 2, interest_open: 1, accrued_until: day(0),
    })]);
    // No dia seguinte, antes do vencimento novo: 100 + 2 + 1. Paga a metade de novo.
    await moveDue(id, 40);
    await apply(receipt(customerId, [[id]], 51.5, { expected_total: 103, received_at: at(1) }));
    const [state] = await states(accountId);
    expect(state).toMatchObject({ due_date: day(40), principal_open: 50, fee_open: 1, interest_open: 0.5, accrued_until: day(0) });
    // Atrasou 30 dias do vencimento novo: mais 1% de juros sobre 50 e a mesma multa.
    expect(await position(state, day(70))).toEqual({ fee: 1, interest: 1, principal: 50 });
    await apply(receipt(customerId, [[id]], 52, { received_at: at(70) }));
    expect(await states(accountId)).toEqual([]);
    const rows = await allocationsOf(id);
    expect(rows.reduce((sum, p) => sum + p.fee, 0)).toBe(4);
    expect(rows.reduce((sum, p) => sum + p.principal, 0)).toBe(200);
  });

  it('multa retirada não volta quando a parcela atrasa de novo; sem a permissão vira alerta', async () => {
    const { customerId, accountId, id } = await lateDebt([100]);
    const receiptId = await apply(receipt(customerId, [[id]], 60, { waive_fee: true, waive_interest: true, expected_total: 100, received_by: cashier.id }));
    expect(await headerOf(receiptId)).toMatchObject({ total: '103.00', waived_fee: '2.00', waived_interest: '1.00', waive_released_by: null });
    expect(await alertsOf(receiptId)).toEqual([
      { kind: 'credit_receipt_release', detail: expect.objectContaining({ action: 'credit.waive_charges', amount: 3 }) },
    ]);
    const [state] = await states(accountId);
    expect(state).toMatchObject({ principal_open: 40, fee_base: 0, fee_open: 0, interest_open: 0 });
    await moveDue(id, 10);
    expect(await position((await states(accountId))[0], day(40))).toEqual({ fee: 0, interest: 0.4, principal: 40 });
  });

  it('retirada liberada por quem tem a permissão, e a liberação aparece na retaguarda', async () => {
    const { customerId, accountId, id } = await lateDebt([100]);
    const receiptId = await apply(receipt(customerId, [[id]], 100, {
      waive_fee: true, waive_interest: true, received_by: cashier.id, releases: { waiver: { supervisor_id: supervisor.id, reason: 'Cliente antigo' } },
    }));
    expect(await alertsOf(receiptId)).toEqual([]);
    expect(await releasesOf(receiptId)).toEqual([
      { action: 'credit.waive_charges', code: null, released_by: supervisor.id, value: 3, requester_limit: 0, reason: 'CLIENTE ANTIGO' },
    ]);
    expect(await states(accountId)).toEqual([]);
    const list = await call(a.admin, 'SELECT * FROM app.list_supervisor_releases($1, NULL, NULL, $2)', [a.branch1.id, 'credit.waive_charges']);
    expect(list).toEqual([expect.objectContaining({ reference_id: receiptId, limit_name: 'Permissão', unit: 'money', value: '3.00' })]);
    // Quem tem a permissão não precisa de liberação.
    const other = await lateDebt([100]);
    const own = await apply(receipt(other.customerId, [[other.id]], 100, { waive_fee: true, waive_interest: true, received_by: supervisor.id }));
    expect([await alertsOf(own), await releasesOf(own)]).toEqual([[], []]);
  });

  it('mínimo da filial: 50% muda o vencimento, um centavo a menos não', async () => {
    const below = await lateDebt([100]);
    await apply(receipt(below.customerId, [[below.id]], 51.49, { expected_total: 103 }));
    expect((await states(below.accountId))[0]).toMatchObject({ due_date: day(-30), principal_open: 50.01 });
    const exact = await lateDebt([100]);
    await apply(receipt(exact.customerId, [[exact.id]], 51.5, { expected_total: 103 }));
    expect((await states(exact.accountId))[0].due_date).toBe(await nextDue(exact.accountId, 0));
  });

  it('produto desmarcado da mesma nota continua devendo, e conta no mínimo', async () => {
    const { customerId, accountId, id } = await lateDebt([60, 140]);
    await apply(receipt(customerId, [[id, 1]], 61.8));
    expect(await states(accountId)).toEqual([expect.objectContaining({
      due_date: day(-30), principal_open: 140, fee_base: 0, fee_open: 2.8, interest_open: 1.4,
      lines: [{ line: 1, amount: 60, open: 0 }, { line: 2, amount: 140, open: 140 }],
    })]);
    // O produto já quitado, marcado de novo, é ignorado.
    const again = await apply(receipt(customerId, [[id, 1], [id, 2]], 144.2));
    expect(await alertsOf(again)).toEqual([]);
    expect(await states(accountId)).toEqual([]);
  });

  it('parcela que ainda não venceu: paga parte e fica com a data', async () => {
    const { customerId, accountId, id } = await lateDebt([100], -20);
    await apply(receipt(customerId, [[id]], 90, { expected_total: 100 }));
    expect(await states(accountId)).toEqual([expect.objectContaining({ due_date: day(20), principal_open: 10, fee_open: 0 })]);
  });
});

describe('desconto e arredondamento', () => {
  it('dentro do limite: abate sem dinheiro, conta como pago e aparece no histórico', async () => {
    const { customerId, accountId, id } = await lateDebt([50, 50], 0);
    const receiptId = await apply(receipt(customerId, [[id]], 94.6, { discount: 5, rounding: 0.4, received_by: cashier.id }));
    expect(await states(accountId)).toEqual([]);
    expect([await alertsOf(receiptId), await releasesOf(receiptId)]).toEqual([[], []]);
    expect((await allocationsOf(id)).map((row) => [row.source, row.principal, row.line_principal])).toEqual([
      ['discount', 5, { 1: 2.5, 2: 2.5 }], ['rounding', 0.4, { 1: 0.2, 2: 0.2 }], ['cash', 94.6, { 1: 47.3, 2: 47.3 }],
    ]);
    const stats = (await ownerPool.query('SELECT app.credit_customer_stats($1) AS s', [customerId])).rows[0].s;
    expect(stats).toMatchObject({ paid_installments: 1, on_time_installments: 1 });
    const info = await detail(customerId);
    expect(info.receipts[0]).toMatchObject({ discount: 5, rounding: 0.4, paid: 94.6 });
  });

  it('acima do limite, com a liberação de quem tem o limite', async () => {
    const { customerId, id } = await lateDebt([100], 0);
    const receiptId = await apply(receipt(customerId, [[id]], 78, {
      discount: 20, rounding: 2, received_by: cashier.id,
      releases: { discount: { supervisor_id: supervisor.id, reason: 'Acordo com o cliente' }, rounding: { supervisor_id: supervisor.id, reason: '' } },
    }));
    expect(await alertsOf(receiptId)).toEqual([]);
    expect(await headerOf(receiptId)).toMatchObject({ discount_released_by: supervisor.id, rounding_released_by: supervisor.id, waive_released_by: null });
    expect((await releasesOf(receiptId)).map((row) => [row.action, row.code, row.value, row.requester_limit, row.reason])).toEqual([
      ['credit.rounding', 'credit_rounding', 2, 0.5, 'ARREDONDAMENTO NO RECEBIMENTO DO CREDIÁRIO'],
      ['credit.discount', 'credit_discount_amount', 20, 5, 'ACORDO COM O CLIENTE'],
      ['credit.discount', 'credit_discount_percent', 20, 10, 'ACORDO COM O CLIENTE'],
    ]);
  });

  it('acima do limite, sem liberação válida: aplica e alerta; vale o menor dos dois limites', async () => {
    // 5% está no limite, mas 10 reais não.
    const money = await lateDebt([200], 0);
    const second = await apply(receipt(money.customerId, [[money.id]], 190, { discount: 10, received_by: cashier.id }));
    expect(await states(money.accountId)).toEqual([]);
    expect(await alertsOf(second)).toEqual([{ kind: 'credit_receipt_release', detail: expect.objectContaining({
      action: 'credit.discount', amount: 10, limits: [expect.objectContaining({ code: 'credit_discount_amount', limit: 5 })],
    }) }]);
    // Quem libera também precisa ter o limite, ser da rede e não ser quem recebeu.
    for (const supervisorId of [operator.id, cashier.id, b.admin.id, 'x']) {
      const debt = await lateDebt([100], 0);
      const id = await apply(receipt(debt.customerId, [[debt.id]], 80, {
        discount: 20, received_by: cashier.id, releases: { discount: { supervisor_id: supervisorId, reason: 'x' } },
      }));
      expect((await alertsOf(id)).map((row) => row.kind)).toEqual(['credit_receipt_release']);
      expect(await releasesOf(id)).toEqual([]);
    }
    // O administrador não tem teto.
    const free = await lateDebt([100], 0);
    const byAdmin = await apply(receipt(free.customerId, [[free.id]], 10, { discount: 80, rounding: 10, received_by: a.admin.id }));
    expect(await alertsOf(byAdmin)).toEqual([]);
  });
});

describe('sincronização', () => {
  it('chegou depois de outro recebimento: aplica no que sobrou, avisa e não recusa', async () => {
    const { customerId, accountId, id } = await lateDebt([100], 0);
    await apply(receipt(customerId, [[id]], 60, { expected_total: 100 }));
    const late = await apply(receipt(customerId, [[id]], 30, { expected_total: 100 }));
    expect(await alertsOf(late)).toEqual([{ kind: 'credit_receipt_balance', detail: expect.objectContaining({ expected: 100, due: 40, amount: 30 }) }]);
    expect((await states(accountId))[0].principal_open).toBe(10);
    const over = await apply(receipt(customerId, [[id]], 100));
    expect(await alertsOf(over)).toEqual([{ kind: 'credit_overpayment', detail: expect.objectContaining({ amount: 100, excess: 90 }) }]);
    expect(await states(accountId)).toEqual([]);
    const gone = await apply(receipt(customerId, [[id]], 5));
    expect((await headerOf(gone)).excess).toBe('5.00');
  });

  it('parcela reparcelada enquanto o caixa estava sem internet: abate as parcelas novas', async () => {
    const { customerId, accountId, id } = await lateDebt([60, 40], 0);
    await call(editor, 'SELECT app.renegotiate_credit($1, $2::jsonb)', [accountId, JSON.stringify({
      installment_ids: [id], reason: 'Acordo com o cliente', expected_total: 100,
      installments: [{ due_date: day(10), amount: 50 }, { due_date: day(40), amount: 50 }],
    })]);
    await apply(receipt(customerId, [[id, 1]], 30, { expected_total: 60 }));
    const list = await states(accountId);
    expect(list.reduce((sum, state) => sum + state.principal_open, 0)).toBe(70);
    await invariants(accountId);
  });

  it('o caminho antigo continua valendo e se divide pelos produtos em aberto', async () => {
    const { customerId, accountId, id } = await lateDebt([60, 40], 0);
    await apply(receipt(customerId, [[id, 2]], 30, { expected_total: 40 }));
    const [result] = await push([['credit_payment', receive(customerId, 35)]]);
    expect(result.status).toBe('applied');
    // 60 e 10 em aberto: 35 é a metade de cada um.
    expect((await states(accountId))[0].lines).toEqual([{ line: 1, amount: 60, open: 30 }, { line: 2, amount: 40, open: 5 }]);
    await invariants(accountId);
  });

  it('pagamento antigo abate a multa e os juros que sobraram, antes do vencimento novo', async () => {
    const { customerId, accountId, id } = await lateDebt([200]);
    await apply(receipt(customerId, [[id]], 103, { expected_total: 206 }));
    await moveDue(id, 20);
    await push([['credit_payment', receive(customerId, 2.4)]]);
    expect((await states(accountId))[0]).toMatchObject({ principal_open: 100, fee_open: 0, interest_open: 0.6 });
    await push([['credit_payment', receive(customerId, 0.6)]]);
    expect((await states(accountId))[0]).toMatchObject({ principal_open: 100, fee_open: 0, interest_open: 0 });
  });

  it('devolução depois de um parcial se divide pelos produtos; venda com recebimento não é cancelada', async () => {
    const { customerId, accountId, id, sale } = await lateDebt([60, 40], 0);
    await apply(receipt(customerId, [[id, 1]], 30, { expected_total: 60 }));
    expect((await ownerPool.query('SELECT app.sale_cancel_blocker(s) AS b FROM sale s WHERE id = $1', [sale.id])).rows[0].b).toBe('FA752');
    const [result] = await push([['sale_return', {
      id: uuidV7(), number: 1, cash_session_id: session, sale_id: sale.id, operator_id: manager.id, authorized_by: null,
      reason: 'Cliente desistiu', destination: 'store_credit', returned_at: at(0),
      items: [{ id: uuidV7(), sale_item_id: sale.items[1].id, quantity: 1, amount: 40 }], total: 40,
    }]]);
    expect(result, JSON.stringify(result)).toMatchObject({ status: 'applied' });
    // 30 e 40 em aberto: os 40 devolvidos se dividem na proporção, com o centavo que sobra no primeiro.
    expect((await states(accountId))[0].lines).toEqual([{ line: 1, amount: 60, open: 12.85 }, { line: 2, amount: 40, open: 17.15 }]);
    await invariants(accountId);
  });

  it('só recusa o que está fora do formato ou é de outra rede', async () => {
    const { customerId, id } = await lateDebt([100], 0);
    const good = receipt(customerId, [[id]], 100);
    for (const [change, code] of [
      [{ id: 'x' }, 'FA962'], [{ lines: [] }, 'FA962'], [{ lines: [{ line: 1 }] }, 'FA962'], [{ payments: [] }, 'FA962'],
      [{ payments: [{ id: uuidV7(), method: 'cash', amount: 0 }] }, 'FA962'], [{ payments: [{ id: uuidV7(), method: 'store_credit', amount: 1 }] }, 'FA962'],
      [{ discount: -1 }, 'FA962'], [{ discount: '1' }, 'FA962'], [{ rounding: 0.001 }, 'FA962'], [{ waive_fee: 'sim' }, 'FA962'],
      [{ expected_total: null }, 'FA962'], [{ received_at: '2026-02-30T10:00:00Z' }, 'FA962'], [{ releases: [] }, 'FA962'],
      [{ received_by: b.admin.id }, 'FA004'], [{ customer_id: uuidV7() }, 'FA834'],
    ]) {
      expect(await pushReceipt({ ...good, ...change }), JSON.stringify(change)).toMatchObject({ status: 'conflict', code });
    }
    const { rows } = await ownerPool.query(
      'SELECT count(*)::int AS n FROM credit_payment p JOIN credit_account c ON c.id = p.account_id WHERE c.customer_id = $1', [customerId]);
    expect(rows[0].n).toBe(0);
  });
});

describe('banco', () => {
  it('as parcelas descem para o PDV com os produtos e o mínimo da filial', async () => {
    const { customerId, id } = await lateDebt([60, 40], 0);
    const data = (await ownerPool.query('SELECT data FROM app.pdv_customer_data($1, ARRAY[$2]::uuid[])', [a.terminal1.id, customerId])).rows[0].data;
    expect(data.credit.installments).toEqual([expect.objectContaining({
      id, fee_open: 0, lines: [{ line: 1, amount: 60, open: 60 }, { line: 2, amount: 40, open: 40 }],
    })]);
    expect(data.credit.policy.amortization_min_percent).toBe(50);
  });

  it('o mínimo é da filial, de 0 a 100', async () => {
    const save = (value) => call(a.admin, 'SELECT app.set_credit_policy($1, $2::jsonb)', [a.branch2.id, JSON.stringify({ amortization_min_percent: value })]);
    await save(70);
    expect((await ownerPool.query('SELECT app.credit_policy_json($1) AS p', [a.branch2.id])).rows[0].p.amortization_min_percent).toBe(70);
    await expect(save(101)).rejects.toSatisfy(hasCode('FA837'));
    await expect(save(-1)).rejects.toSatisfy(hasCode('FA837'));
    await save(50);
  });

  it('o recebimento não muda nem se apaga, e a aplicação não lê a tabela direto', async () => {
    const { customerId, id } = await lateDebt([10], 0);
    const receiptId = await apply(receipt(customerId, [[id]], 10));
    await expect(ownerPool.query('UPDATE credit_receipt SET discount = 1 WHERE id = $1', [receiptId])).rejects.toSatisfy(hasCode('FA104'));
    await expect(ownerPool.query('DELETE FROM credit_receipt WHERE id = $1', [receiptId])).rejects.toThrow();
    await expect(ownerPool.query("UPDATE credit_allocation SET line_principal = '{}' WHERE installment_id = $1", [id])).rejects.toSatisfy(hasCode('FA104'));
    expect(await call(a.admin, 'SELECT id FROM credit_receipt')).toEqual([]);
    await expect(call(a.admin, 'SELECT app.credit_states_by_line($1)', [uuidV7()])).rejects.toThrow(/permission denied|permissão/);
  });

  it('nenhum perfil recebe a permissão nem os limites novos', async () => {
    const { rows } = await ownerPool.query(`
      SELECT r.name FROM role r JOIN role_permission rp ON rp.role_id = r.id JOIN permission p ON p.id = rp.permission_id
       WHERE p.code = 'credit.waive_charges' AND r.economic_group_id = $1
      UNION ALL
      SELECT r.name FROM role r JOIN role_limit l ON l.role_id = r.id JOIN limit_type t ON t.id = l.limit_type_id
       WHERE t.code IN ('credit_discount_percent', 'credit_discount_amount', 'credit_rounding') AND r.economic_group_id = $1`, [b.group.id]);
    expect(rows.filter((row) => row.name !== 'ADMINISTRADOR')).toEqual([]);
  });

  it('os abatimentos antigos são divididos pelos produtos na ordem em que aconteceram', async () => {
    const { customerId, accountId, id } = await lateDebt([33.33, 66.67], 0);
    for (const amount of [10, 0.01, 45.5]) await push([['credit_payment', receive(customerId, amount)]]);
    const expected = (await allocationsOf(id)).map((row) => row.line_principal);
    expect(expected).toHaveLength(3);
    const open = (await states(accountId))[0].lines;
    const migration = readFileSync(new URL('../migrations/0306_credit_receipt.sql', import.meta.url), 'utf8').replaceAll('\r\n', '\n');
    const backfill = /\[backfill\][^\n]*\n([\s\S]*?)-- \[\/backfill\]/.exec(migration)[1];
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query('ALTER TABLE credit_allocation ALTER COLUMN line_principal DROP NOT NULL');
      // Como na migration: os outros gatilhos (auditoria e padrão das tabelas) continuam ligados.
      await client.query('ALTER TABLE credit_allocation DISABLE TRIGGER block_immutable_columns');
      await client.query('UPDATE credit_allocation SET line_principal = NULL WHERE installment_id = $1', [id]);
      await client.query(backfill);
      await client.query('ALTER TABLE credit_allocation ALTER COLUMN line_principal SET NOT NULL');
      const { rows } = await client.query('SELECT line_principal FROM credit_allocation WHERE installment_id = $1 ORDER BY id', [id]);
      expect(rows.map((row) => row.line_principal)).toEqual(expected);
      expect((await client.query('SELECT app.credit_states_by_line($1) AS s', [accountId])).rows[0].s[0].lines).toEqual(open);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
