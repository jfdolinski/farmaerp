import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Crediário (pedido de 17/12): bloqueio desligado com 0 dias, alterar vencimento, reparcelar e
// débito avulso, na retaguarda e no PDV.

let a;
let operator;
let manager;
let editor;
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
const accountRow = async (accountId) => (await ownerPool.query('SELECT * FROM credit_account WHERE id = $1', [accountId])).rows[0];
const summary = async (accountId) =>
  (await ownerPool.query('SELECT app.credit_summary(a, app.credit_today()) AS s FROM credit_account a WHERE id = $1', [accountId])).rows[0].s;
const states = async (accountId) => (await ownerPool.query('SELECT app.credit_states($1) AS s', [accountId])).rows[0].s;
const detail = async (customerId, user = editor) => (await call(user, 'SELECT app.credit_account_detail($1) AS d', [customerId]))[0].d;
const installmentsOf = async (saleId) => (await ownerPool.query(
  'SELECT id, number, amount::float AS amount, due_date::text FROM credit_installment WHERE sale_id = $1 ORDER BY number', [saleId],
)).rows;

let saleNumber = 0;
/** Venda no crediário com as parcelas informadas ([due_date, amount]). */
async function creditSale(customerId, parts) {
  saleNumber += 1;
  const total = parts.reduce((sum, [, amount]) => sum + amount, 0);
  const installments = parts.map(([dueDate, amount], i) => ({ number: i + 1, due_date: dueDate, amount }));
  const payload = {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: customerId,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: productId, barcode_id: null, quantity: 1, unit_price: total, discount: 0, total, batch_id: null }],
    payments: [{ id: uuidV7(), method: 'store_credit', amount: total, installments }], subtotal: total, discount_total: 0, total,
  };
  const [result] = await push([['sale', payload]]);
  expect(result.status).toBe('applied');
  return payload.id;
}
/** Parcela vencida há [days] dias (direto no banco, só para o teste). */
const overdue = (installmentId, days) => ownerPool.query('UPDATE credit_installment SET due_date = $2 WHERE id = $1', [installmentId, day(-days)]);
const receive = (customerId, amount, extra = {}) => ({
  id: uuidV7(), cash_session_id: session, customer_id: customerId, received_by: operator.id,
  received_at: new Date().toISOString(), method: 'cash', amount, ...extra,
});

beforeAll(async () => {
  ({ a } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, roleId) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, roleId, a.branch1.id]);
    return user;
  };
  operator = await person(`Operador ${tag()}`, await roleOf('Operador de caixa'));
  manager = await person(`Gerente ${tag()}`, await roleOf('Gerente'));
  // Perfil com as permissões novas (nenhum perfil padrão recebe).
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Crediário ${tag()}`])).rows[0].id;
  await ownerPool.query(
    'INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)',
    [role, ['credit.view', 'credit.change_due', 'credit.renegotiate', 'credit.debit', 'sales.sell']],
  );
  editor = await person(`Crediarista ${tag()}`, role);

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

describe('bloqueio por atraso', () => {
  it('com 0 dias o atraso não bloqueia; com dias, bloqueia', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId);
    const saleId = await creditSale(customerId, [[day(30), 50]]);
    await overdue((await installmentsOf(saleId))[0].id, 40);
    expect(await summary(accountId)).toMatchObject({ overdue_days: 40, blocked_by_overdue: true });
    await call(a.admin, 'SELECT app.set_credit_policy($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ block_after_days: 0 })]);
    try {
      expect(await summary(accountId)).toMatchObject({ overdue_days: 40, blocked_by_overdue: false });
      const data = (await ownerPool.query('SELECT data FROM app.pdv_customer_data($1, ARRAY[$2]::uuid[])', [a.terminal1.id, customerId])).rows[0].data;
      expect(data.credit.policy.block_after_days).toBe(0);
      // Sem bloqueio, a venda com atraso não gera o alerta de atraso.
      const late = await creditSale(customerId, [[day(30), 5]]);
      expect((await ownerPool.query("SELECT kind FROM sale_alert WHERE sale_id = $1 AND kind = 'credit_overdue'", [late])).rows).toEqual([]);
    } finally {
      await call(a.admin, 'SELECT app.set_credit_policy($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ block_after_days: 30 })]);
    }
    await call(a.admin, 'SELECT app.set_credit_policy($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ block_after_days: 32767 })]);
    expect(await summary(accountId)).toMatchObject({ blocked_by_overdue: false });
    await call(a.admin, 'SELECT app.set_credit_policy($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ block_after_days: 30 })]);
  });
});

describe('alterar o vencimento', () => {
  it('só com a permissão, motivo e data válida; multa e juros passam a contar do vencimento novo', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId);
    const saleId = await creditSale(customerId, [[day(30), 100], [day(60), 100]]);
    const [first, second] = await installmentsOf(saleId);
    await overdue(first.id, 40);
    expect(await summary(accountId)).toMatchObject({ overdue_principal: 100, blocked_by_overdue: true });
    const change = (user, id, due, reason) => call(user, 'SELECT app.change_credit_due_date($1, $2, $3)', [id, due, reason]);

    await expect(change(manager, first.id, day(10), 'Combinado')).rejects.toSatisfy(hasCode('FA002'));
    await expect(change(editor, first.id, day(10), ' ')).rejects.toSatisfy(hasCode('FA302'));
    await expect(change(editor, first.id, day(-1), 'Combinado')).rejects.toSatisfy(hasCode('FA349'));
    await expect(change(editor, first.id, 'amanhã', 'Combinado')).rejects.toSatisfy(hasCode('FA349'));
    await expect(change(editor, first.id, day(2000), 'Combinado')).rejects.toSatisfy(hasCode('FA349'));
    await expect(change(editor, second.id, second.due_date, 'Combinado')).rejects.toSatisfy(hasCode('FA349'));
    await expect(change(editor, uuidV7(), day(10), 'Combinado')).rejects.toSatisfy(hasCode('FA348'));

    await change(editor, first.id, day(10), 'Cliente pediu para o dia 10');
    expect(await summary(accountId)).toMatchObject({ overdue_principal: 0, charges_open: 0, blocked_by_overdue: false });
    const info = await detail(customerId);
    expect(info.can_change_due).toBe(true);
    expect(info.installments.find((i) => i.id === first.id)).toMatchObject({ due_date: day(10), position: { fee: 0, interest: 0, principal: 100 } });
    expect(info.events[0]).toMatchObject({
      kind: 'due_date', reason: 'Cliente pediu para o dia 10', changed_by_name: editor.name,
      detail: { installment_id: first.id, number: 1, old_due_date: day(-40), new_due_date: day(10) },
    });
    // O vencimento novo desce para o PDV.
    const data = (await ownerPool.query('SELECT data FROM app.pdv_customer_data($1, ARRAY[$2]::uuid[])', [a.terminal1.id, customerId])).rows[0].data;
    expect(data.credit.installments.find((s) => s.id === first.id).due_date).toBe(day(10));

    // Quitada: não muda mais.
    await push([['credit_payment', receive(customerId, 100, { installment_ids: [first.id] })]]);
    await expect(change(editor, first.id, day(20), 'De novo')).rejects.toSatisfy(hasCode('FA348'));
  });

  it('parcela vencida e paga em parte: os juros já contados ficam, os novos contam do vencimento novo', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId);
    const saleId = await creditSale(customerId, [[day(30), 100]]);
    const [only] = await installmentsOf(saleId);
    await overdue(only.id, 30);
    await push([['credit_payment', receive(customerId, 10, { installment_ids: [only.id] })]]);
    const before = (await states(accountId))[0];
    await call(editor, 'SELECT app.change_credit_due_date($1, $2, $3)', [only.id, day(5), 'Acordo']);
    const [after] = await states(accountId);
    expect(after).toMatchObject({ due_date: day(5), principal_open: before.principal_open, interest_open: before.interest_open });
    expect((await summary(accountId)).overdue_days).toBe(0);
  });
});

describe('reparcelar', () => {
  it('junta as parcelas com encargos de hoje e divide; as antigas ficam quitadas, não apagadas', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId, 1000);
    const saleId = await creditSale(customerId, [[day(30), 100], [day(60), 100], [day(90), 50]]);
    const [i1, i2, i3] = await installmentsOf(saleId);
    await overdue(i1.id, 20);
    const info = await detail(customerId);
    const pos = info.installments.find((i) => i.id === i1.id).position;
    const expectedTotal = Math.round((pos.fee + pos.interest + 100 + 100) * 100) / 100;
    const renegotiate = (user, data) => call(user, 'SELECT app.renegotiate_credit($1, $2::jsonb) AS id', [accountId, JSON.stringify(data)]);
    const base = { installment_ids: [i1.id, i2.id], expected_total: expectedTotal, reason: 'Acordo com o cliente' };
    const plan = [{ due_date: day(15), amount: 110 }, { due_date: day(45), amount: 100 }];

    await expect(renegotiate(manager, { ...base, installments: plan })).rejects.toSatisfy(hasCode('FA002'));
    await expect(renegotiate(editor, { ...base, installments: plan, reason: '' })).rejects.toSatisfy(hasCode('FA302'));
    await expect(renegotiate(editor, { ...base, expected_total: 1, installments: plan })).rejects.toSatisfy(hasCode('FA348'));
    await expect(renegotiate(editor, { ...base, installment_ids: [i1.id, uuidV7()], installments: plan })).rejects.toSatisfy(hasCode('FA348'));
    await expect(renegotiate(editor, { ...base, installments: [] })).rejects.toSatisfy(hasCode('FA350'));
    await expect(renegotiate(editor, { ...base, installments: [plan[1], plan[0]] })).rejects.toSatisfy(hasCode('FA350'));
    await expect(renegotiate(editor, { ...base, installments: [{ due_date: day(10), amount: 0 }] })).rejects.toSatisfy(hasCode('FA350'));
    await expect(renegotiate(editor, { ...base, installments: [{ due_date: day(10), amount: 1.234 }] })).rejects.toSatisfy(hasCode('FA350'));
    await expect(renegotiate(editor, { ...base, installments: [{ due_date: day(-3), amount: 10 }] })).rejects.toSatisfy(hasCode('FA349'));

    // Valor editado (210, perto do total de hoje) em 2 parcelas novas.
    const [{ id: operationId }] = await renegotiate(editor, { ...base, installments: plan });
    const open = await states(accountId);
    expect(open.map((s) => [s.sale_id, s.number, s.amount, s.due_date])).toEqual([
      [operationId, 1, 110, day(15)], [operationId, 2, 100, day(45)], [saleId, 3, 50, i3.due_date],
    ]);
    expect(await summary(accountId)).toMatchObject({ principal_open: 260, charges_open: 0, overdue_principal: 0, available: 740 });
    // As antigas continuam lá, quitadas pelo reparcelamento (sem recebimento no caixa).
    const closed = (await ownerPool.query(
      'SELECT installment_id, payment_id, principal::float AS principal FROM credit_allocation WHERE operation_id = $1 ORDER BY principal', [operationId],
    )).rows;
    expect(closed).toEqual([
      { installment_id: expect.any(String), payment_id: null, principal: 100 }, { installment_id: expect.any(String), payment_id: null, principal: 100 },
    ]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM credit_installment WHERE sale_id = $1 AND deleted_at IS NULL', [saleId])).rows[0].n).toBe(3);
    const after = await detail(customerId);
    expect(after.installments.filter((i) => i.renegotiated).map((i) => i.id).sort()).toEqual([i1.id, i2.id].sort());
    expect(after.installments.find((i) => i.sale_id === operationId)).toMatchObject({
      source: 'renegotiation', sale_code: 'Reparcelamento', count: 2, operation_reason: 'Acordo com o cliente', paid_principal: 0,
    });
    expect(after.events[0]).toMatchObject({
      kind: 'renegotiation', reason: 'Acordo com o cliente', detail: { operation_id: operationId, old_count: 2, new_count: 2, total: 210, original_total: expectedTotal },
    });
    expect(after.payments).toEqual([]);
    // PDV: as parcelas novas com o reparcelamento no lugar da venda.
    const data = (await ownerPool.query('SELECT data FROM app.pdv_customer_data($1, ARRAY[$2]::uuid[])', [a.terminal1.id, customerId])).rows[0].data;
    expect(data.credit.sales.find((s) => s.sale_id === operationId)).toMatchObject({
      code: 'Reparcelamento', installment_count: 2, items: [{ line: 1, name: 'Acordo com o cliente', quantity: 1, total: 210 }],
    });
    // A venda reparcelada não pode mais ser cancelada (como a venda com parcela paga).
    expect((await ownerPool.query('SELECT app.sale_cancel_blocker(s) AS b FROM sale s WHERE id = $1', [saleId])).rows[0].b).toBe('FA752');
    // Reparcelar de novo a mesma parcela: já não está em aberto.
    await expect(renegotiate(editor, { ...base, installments: plan })).rejects.toSatisfy(hasCode('FA348'));
  });

  it('recebimento do PDV marcado numa parcela que foi reparcelada vai para as parcelas novas', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId);
    const saleId = await creditSale(customerId, [[day(30), 80]]);
    const [old] = await installmentsOf(saleId);
    const [{ id: operationId }] = await call(editor, 'SELECT app.renegotiate_credit($1, $2::jsonb) AS id', [accountId, JSON.stringify({
      installment_ids: [old.id], expected_total: 80, reason: 'Dividir em duas',
      installments: [{ due_date: day(30), amount: 40 }, { due_date: day(60), amount: 40 }],
    })]);
    const payment = receive(customerId, 40, { installment_ids: [old.id] });
    expect((await push([['credit_payment', payment]]))[0].status).toBe('applied');
    const rows = (await ownerPool.query(
      `SELECT i.operation_id, i.number, al.principal::float AS principal FROM credit_allocation al
         JOIN credit_installment i ON i.id = al.installment_id WHERE al.payment_id = $1`, [payment.id],
    )).rows;
    expect(rows).toEqual([{ operation_id: operationId, number: 1, principal: 40 }]);
    expect(Number((await ownerPool.query('SELECT excess FROM credit_payment WHERE id = $1', [payment.id])).rows[0].excess)).toBe(0);
    expect((await ownerPool.query('SELECT installment_ids FROM credit_payment WHERE id = $1', [payment.id])).rows[0].installment_ids).toEqual([old.id]);
  });
});

describe('débito avulso', () => {
  it('dívida nova com valor, vencimento e motivo', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId, 300);
    const debit = (user, amount, due, reason) => call(user, 'SELECT app.add_credit_debit($1, $2, $3, $4) AS id', [accountId, amount, due, reason]);
    await expect(debit(manager, 50, day(10), 'Taxa de entrega')).rejects.toSatisfy(hasCode('FA002'));
    await expect(debit(editor, 0, day(10), 'Taxa de entrega')).rejects.toSatisfy(hasCode('FA351'));
    await expect(debit(editor, 10.555, day(10), 'Taxa de entrega')).rejects.toSatisfy(hasCode('FA351'));
    await expect(debit(editor, 50, day(-1), 'Taxa de entrega')).rejects.toSatisfy(hasCode('FA349'));
    await expect(debit(editor, 50, day(10), '')).rejects.toSatisfy(hasCode('FA302'));
    const [{ id }] = await debit(editor, 50, day(10), 'Taxa de entrega');
    expect((await states(accountId)).map((s) => [s.sale_id, s.number, s.amount, s.due_date])).toEqual([[id, 1, 50, day(10)]]);
    expect(await summary(accountId)).toMatchObject({ principal_open: 50, available: 250 });
    expect((await ownerPool.query('SELECT app.credit_has_debt($1) AS d', [customerId])).rows[0].d).toBe(true);
    const info = await detail(customerId);
    expect(info.installments[0]).toMatchObject({ source: 'debit', sale_code: 'Débito avulso', count: 1, operation_reason: 'Taxa de entrega' });
    expect(info.events[0]).toMatchObject({ kind: 'debit', reason: 'Taxa de entrega', detail: { operation_id: id, amount: 50, due_date: day(10) } });
    // O débito é recebido no caixa como qualquer parcela.
    await push([['credit_payment', receive(customerId, 50, { installment_ids: [(await states(accountId))[0].id] })]]);
    expect(await states(accountId)).toEqual([]);
  });
});

describe('ações do crediário pelo PDV', () => {
  it('com a permissão do operador na filial do terminal; devolve o cliente atualizado', async () => {
    const customerId = await newCustomer();
    const accountId = await openAccount(customerId);
    const action = (operatorId, kind, data) =>
      atTerminal('SELECT app.pdv_credit_action($1, $2, $3, $4::jsonb) AS r', [operatorId, customerId, kind, JSON.stringify(data)]);
    await expect(action(operator.id, 'debit', { amount: 20, due_date: day(5), reason: 'Ajuste' })).rejects.toSatisfy(hasCode('FA002'));
    await expect(action(editor.id, 'outra', {})).rejects.toSatisfy(hasCode('FA005'));
    await expect(action(editor.id, 'debit', { amount: '20', due_date: day(5), reason: 'Ajuste' })).rejects.toSatisfy(hasCode('FA351'));
    const [{ r: afterDebit }] = await action(editor.id, 'debit', { amount: 20, due_date: day(5), reason: 'Ajuste' });
    expect(afterDebit.credit.installments).toEqual([expect.objectContaining({ amount: 20, due_date: day(5) })]);
    const installmentId = afterDebit.credit.installments[0].id;
    await expect(action(editor.id, 'due_date', { installment_id: 'nada', due_date: day(9), reason: 'x' })).rejects.toSatisfy(hasCode('FA348'));
    const [{ r: afterDue }] = await action(editor.id, 'due_date', { installment_id: installmentId, due_date: day(9), reason: 'Pediu' });
    expect(afterDue.credit.installments[0].due_date).toBe(day(9));
    const [{ r: afterRenegotiation }] = await action(editor.id, 'renegotiate', {
      installment_ids: [installmentId], expected_total: 20, reason: 'Em duas',
      installments: [{ due_date: day(10), amount: 10 }, { due_date: day(40), amount: 10 }],
    });
    expect(afterRenegotiation.credit.installments.map((s) => s.amount)).toEqual([10, 10]);
    const operation = (await ownerPool.query("SELECT branch_id, terminal_id, created_by FROM credit_operation WHERE account_id = $1 AND kind = 'renegotiation'", [accountId])).rows[0];
    expect(operation).toEqual({ branch_id: a.branch1.id, terminal_id: a.terminal1.id, created_by: editor.id });
    expect((await accountRow(accountId)).status).toBe('active');
  });
});
