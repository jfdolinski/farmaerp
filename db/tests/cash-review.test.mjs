import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Fechamento de caixa na retaguarda: o extrato por forma de pagamento (que é a conta do esperado), a
// troca da forma, a correção do valor informado, a conclusão e a reabertura da conferência.
let a;
let b;
let product;
let operator;
let viewer;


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
const DRAWER = ['cash', 'credit_card', 'debit_card', 'pix'];
const query = async (user, sql, params = []) => asUser(user, async (c) => (await c.query(sql, params)).rows);

const openSession = async (float = 100) => {
  const id = uuidV7();
  expect(codes(await push(a.terminal1, [['cash_session_open', { id, operator_id: operator.id, opened_at: iso(), opening_float: float }]]))).toEqual([['applied', null]]);
  return id;
};
const close = (session, counts = {}) => push(a.terminal1, [['cash_session_close', {
  cash_session_id: session, closed_by: operator.id, closed_at: iso(), counts: { cash: 0, credit_card: 0, debit_card: 0, pix: 0, ...counts }, note: null,
}]]);
let saleNumber = 600000 + randomInt(90000);
const sale = (session, payments, overrides = {}) => {
  saleNumber += 1;
  const total = payments.reduce((sum, p) => sum + p.amount - (p.change ?? 0), 0);
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, sold_at: iso(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: total, discount: 0, total }],
    payments: payments.map((p) => ({ id: uuidV7(), ...p })), subtotal: total, discount_total: 0, total, ...overrides,
  };
};
let returnNumber = 0;
const refund = (session, sold, amount, destination) => {
  returnNumber += 1;
  return {
    id: uuidV7(), number: returnNumber, cash_session_id: session, sale_id: sold.id, operator_id: a.admin.id, authorized_by: null,
    reason: 'Cliente desistiu', destination, returned_at: iso(), total: amount,
    items: [{ id: uuidV7(), sale_item_id: sold.items[0].id, quantity: 1, amount }],
  };
};
const movement = (session, overrides = {}) => ({
  id: uuidV7(), cash_session_id: session, kind: 'withdrawal', amount: 50, reason: 'Sangria de rotina', operator_id: a.admin.id,
  released_by: null, moved_at: iso(), ...overrides,
});
const apply = async (entries) => expect(codes(await push(a.terminal1, entries))).toEqual(entries.map(() => ['applied', null]));
const cancel = (sold) => ownerPool.query('SELECT app.cancel_sale_effects(s, $2, $3) FROM sale s WHERE s.id = $1', [sold.id, a.admin.id, 'Cliente desistiu da compra']);
const detail = async (session, user = a.admin) => (await query(user, 'SELECT app.cash_session_detail($1) AS d', [session]))[0].d;
const expected = async (session) => Object.fromEntries(
  (await ownerPool.query('SELECT method, expected::float AS v FROM app.cash_expected($1)', [session])).rows.map((r) => [r.method, r.v]));
const form = async (kind) => (await ownerPool.query(
  'SELECT id FROM payment_form WHERE economic_group_id = $1 AND kind = $2 AND deleted_at IS NULL ORDER BY position LIMIT 1', [a.group.id, kind])).rows[0].id;
const change = (session, source, payment, { method = null, formId = null } = {}, user = a.admin) =>
  query(user, 'SELECT app.change_cash_payment($1, $2, $3, $4, $5)', [session, source, payment, method, formId]);
const counts = (session, values, reason, user = a.admin) =>
  query(user, 'SELECT app.change_cash_counts($1, $2::jsonb, $3)', [session, JSON.stringify(values), reason]);
const finish = (session, user = a.admin) => query(user, 'SELECT app.finish_cash_review($1)', [session]);
const reopen = (session, reason, user = a.admin) => query(user, 'SELECT app.reopen_cash_review($1, $2)', [session, reason]);
/** Soma das linhas da tela por forma: tem de dar os totais dos cards e o esperado. */
const sums = (info) => {
  const out = {};
  for (const line of info.entries.flatMap((e) => e.lines)) out[line.method] = Math.round(((out[line.method] ?? 0) + line.amount) * 100) / 100;
  return out;
};
const drawer = (totals) => Object.fromEntries(DRAWER.map((m) => [m, totals[m] ?? 0]));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  product = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id };
  });
  const person = async (name) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = $2', [role.id, name === 'Caixa' ? 'sales.sell' : 'sales.view']);
    return user;
  };
  operator = await person('Caixa');
  viewer = await person('Consulta');
});
afterAll(closePools);

describe('extrato do caixa', () => {
  it('junta tudo em ordem, e a soma das linhas é o esperado de cada forma', async () => {
    const session = await openSession(100);
    const withChange = sale(session, [{ method: 'cash', amount: 50, change: 10 }, { method: 'pix', amount: 25 }]);
    const returned = sale(session, [{ method: 'cash', amount: 30 }]);
    const credited = sale(session, [{ method: 'debit_card', amount: 20 }]);
    const unpaid = sale(session, [{ method: 'credit_card', amount: 15 }]);
    const canceled = sale(session, [{ method: 'cash', amount: 99 }]);
    const delivered = sale(session, [{ method: 'cash', amount: 23 }]);
    await apply([['sale', withChange], ['sale', returned], ['sale', credited], ['sale', unpaid], ['sale', canceled], ['sale', delivered],
      ['sale_delivery', { sale_id: delivered.id, address: 'Rua das Flores, 10', payment_on_delivery: true, change_for: '100.00' }]]);
    const cashBack = refund(session, returned, 30, 'cash');
    const asCredit = refund(session, credited, 20, 'credit');
    const waiting = refund(session, unpaid, 15, 'cash');
    await apply([['sale_return', cashBack], ['sale_return', asCredit], ['sale_return', waiting]]);
    const returnCode = (await ownerPool.query('SELECT code FROM sale_return WHERE id = $1', [cashBack.id])).rows[0].code;
    await apply([
      ['cash_movement', movement(session, { amount: 30, reason: 'Devolução', return_id: cashBack.id })],
      ['cash_movement', movement(session, { kind: 'supply', amount: 40, reason: 'Troco do cofre' })],
      ['cash_movement', movement(session, { amount: 60 })],
    ]);
    await cancel(canceled);

    const info = await detail(session);
    // 100 de fundo + 40 da venda + 30 da venda - 30 devolvidos + 40 de suprimento - 60 de sangria - 77 de troco do entregador.
    expect(await expected(session)).toEqual({ cash: 43, credit_card: 15, debit_card: 20, pix: 25 });
    expect(drawer(sums(info))).toEqual(await expected(session));
    expect(sums(info)).toEqual(info.totals);
    expect(info.totals.return_credit).toBe(-20);
    expect(info.entries[0]).toMatchObject({ kind: 'opening', total: 100, person_name: operator.name });
    const times = info.entries.map((e) => Date.parse(e.moved_at));
    expect(times).toEqual([...times].sort((x, y) => x - y));

    const kinds = info.entries.map((e) => e.kind).sort();
    expect(kinds).toEqual(['canceled_sale', 'delivery_change', 'opening', 'return', 'return_document', 'return_document', 'sale', 'sale', 'sale', 'sale', 'sale', 'supply', 'withdrawal']);
    // A devolução em dinheiro e a sangria que a pagou são uma linha só, negativa; a que ainda não foi paga não tem valor.
    expect(info.entries.find((e) => e.kind === 'return')).toMatchObject({ code: returnCode, total: -30, sale_id: returned.id, return_id: cashBack.id });
    expect(info.entries.find((e) => e.return_id === waiting.id)).toMatchObject({ total: 0, lines: [], return_total: 15, return_paid: false });
    expect(info.entries.find((e) => e.kind === 'canceled_sale')).toMatchObject({ sale_id: canceled.id, total: 0, lines: [], canceled: true });
    expect(info.entries.find((e) => e.sale_id === delivered.id && e.kind === 'sale')).toMatchObject({ total: 0, on_delivery: 23 });
    expect(info.entries.find((e) => e.sale_id === withChange.id).lines.map((l) => [l.method, l.amount])).toEqual([['cash', 40], ['pix', 25]]);

    // A lista traz os mesmos totais.
    const listed = (await query(a.admin, "SELECT * FROM app.list_cash_sessions(NULL, NULL, NULL, 'open')")).find((row) => row.id === session);
    expect(listed.totals).toEqual(info.totals);
  });

  it('a baixa da entrega entra no caixa que baixou, com o troco de volta', async () => {
    const first = await openSession(0);
    const sold = sale(first, [{ method: 'cash', amount: 23 }]);
    await apply([['sale', sold], ['sale_delivery', { sale_id: sold.id, address: 'Rua das Flores, 10', payment_on_delivery: true, change_for: '100.00' }]]);
    expect((await expected(first)).cash).toBe(-77);
    await close(first);
    const second = await openSession(0);
    const delivery = (await ownerPool.query('SELECT id FROM sale_delivery WHERE sale_id = $1', [sold.id])).rows[0].id;
    // Outro turno conclui só depois de iniciar a baixa com a central, como faz o PDV.
    await asTerminal(a.terminal1, (c) => c.query('SELECT app.pdv_delivery_claim($1, $2)', [delivery, second]));
    await apply([['delivery_settlement', {
      sale_delivery_id: delivery, cash_session_id: second, operator_id: operator.id, settled_at: iso(), receipts: [{ method: 'cash', amount: '13.00' }, { method: 'pix', amount: '10.00' }],
    }]]);
    expect(await expected(second)).toEqual({ cash: 90, credit_card: 0, debit_card: 0, pix: 10 });
    const entry = (await detail(second)).entries.find((e) => e.kind === 'delivery');
    expect(entry).toMatchObject({ sale_id: sold.id, total: 100, person_name: operator.name });

    // Trocar a forma recebida na entrega muda o esperado, mas não o troco.
    const pix = entry.lines.find((l) => l.method === 'pix');
    await change(second, 'delivery', pix.payment_id, { method: 'debit_card' });
    expect(await expected(second)).toEqual({ cash: 90, credit_card: 0, debit_card: 10, pix: 0 });
  });

  it('venda cancelada depois do fechamento continua na conferência; o reembolso sai do caixa aberto', async () => {
    const session = await openSession(0);
    const sold = sale(session, [{ method: 'cash', amount: 30 }]);
    await apply([['sale', sold]]);
    await close(session, { cash: 30 });
    const next = await openSession(0);
    await cancel(sold);
    const info = await detail(session);
    expect(info.totals.cash).toBe(30);
    expect(sums(info)).toEqual(info.totals);
    expect(info.entries.find((e) => e.sale_id === sold.id)).toMatchObject({ kind: 'sale', canceled: true, total: 30 });
    expect(info.entries.some((e) => e.kind === 'adjustment')).toBe(false);
    expect((await detail(next)).entries.find((e) => e.kind === 'cancel_refund')).toMatchObject({ total: -30, sale_id: sold.id });
    // Venda cancelada não troca mais de forma.
    await expect(change(session, 'sale', sold.payments[0].id, { formId: await form('pix') })).rejects.toSatisfy(hasCode('FA006'));
  });
});

describe('troca da forma de pagamento', () => {
  it('no caixa aberto e no fechado: o valor líquido muda de coluna, a diferença e o alerta acompanham', async () => {
    const session = await openSession(0);
    const sold = sale(session, [{ method: 'cash', amount: 50, change: 10 }]);
    const card = sale(session, [{ method: 'credit_card', amount: 20, card_brand: 'VISA', authorization_code: 'A1' }]);
    await apply([['sale', sold], ['sale', card]]);
    await change(session, 'sale', card.payments[0].id, { formId: await form('debit_card') });
    expect(await expected(session)).toEqual({ cash: 40, credit_card: 0, debit_card: 20, pix: 0 });
    expect((await ownerPool.query('SELECT method, card_brand, authorization_code FROM sale_payment WHERE id = $1', [card.payments[0].id])).rows[0])
      .toEqual({ method: 'debit_card', card_brand: 'VISA', authorization_code: 'A1' });

    // O operador contou o PIX que registrou como dinheiro.
    await close(session, { pix: 40, debit_card: 20 });
    expect((await detail(session)).alerts).toEqual([expect.objectContaining({ kind: 'closing_difference', detail: { cash: -40, pix: 40 } })]);
    await change(session, 'sale', sold.payments[0].id, { formId: await form('pix') });
    expect((await ownerPool.query('SELECT method, amount::float, change_amount::float, payment_form_id FROM sale_payment WHERE id = $1', [sold.payments[0].id])).rows[0])
      .toEqual({ method: 'pix', amount: 40, change_amount: 0, payment_form_id: await form('pix') });
    const info = await detail(session);
    expect(info.counts.map((c) => [c.method, c.expected, c.difference])).toEqual([['cash', 0, 0], ['credit_card', 0, 0], ['debit_card', 20, 0], ['pix', 40, 0]]);
    expect(info.alerts).toEqual([]);
    expect(sums(info)).toEqual(info.totals);
    expect(info.history.map((h) => [h.kind, h.detail.from, h.detail.to, h.detail.amount, h.user_name])).toEqual([
      ['payment_changed', 'cash', 'pix', 40, a.admin.name], ['payment_changed', 'credit_card', 'debit_card', 20, a.admin.name],
    ]);
    // A mesma forma de novo não grava nada.
    await change(session, 'sale', sold.payments[0].id, { formId: await form('pix') });
    expect((await detail(session)).history).toHaveLength(2);
  });

  it('só entre as quatro formas, com permissão, no caixa certo; sem o registro da troca o pagamento não muda', async () => {
    const session = await openSession(0);
    const other = await openSession(0);
    const sold = sale(session, [{ method: 'cash', amount: 10 }]);
    await apply([['sale', sold]]);
    const payment = sold.payments[0].id;
    const pix = await form('pix');
    await expect(change(session, 'sale', payment, { formId: await form('agreement') })).rejects.toSatisfy(hasCode('FA430'));
    await expect(change(session, 'sale', payment, { formId: uuidV7() })).rejects.toSatisfy(hasCode('FA430'));
    await expect(change(other, 'sale', payment, { formId: pix })).rejects.toSatisfy(hasCode('FA006'));
    await expect(change(session, 'credit', payment, { method: 'pix' })).rejects.toSatisfy(hasCode('FA006'));
    await expect(change(session, 'sale', payment, { formId: pix }, viewer)).rejects.toSatisfy(hasCode('FA002'));
    await expect(change(session, 'sale', payment, { formId: pix }, operator)).rejects.toSatisfy(hasCode('FA006'));
    await expect(change(session, 'sale', payment, { formId: pix }, b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(ownerPool.query("UPDATE sale_payment SET method = 'pix' WHERE id = $1", [payment])).rejects.toSatisfy(hasCode('FA104'));
    expect((await expected(session)).cash).toBe(10);
  });
});

describe('conferência', () => {
  it('valor informado com motivo, guardando o digitado; concluída trava, reaberta volta', async () => {
    const session = await openSession(50);
    const sold = sale(session, [{ method: 'pix', amount: 10 }]);
    await apply([['sale', sold]]);
    await expect(counts(session, { cash: 50 }, 'Contei de novo')).rejects.toSatisfy(hasCode('FA432'));
    await expect(finish(session)).rejects.toSatisfy(hasCode('FA432'));
    await close(session, { cash: 45, pix: 10 });
    const state = async (status) => (await query(a.admin, 'SELECT id FROM app.list_cash_sessions(NULL, NULL, NULL, $1)', [status])).some((row) => row.id === session);
    expect([await state('open'), await state('review'), await state('closed')]).toEqual([false, true, false]);

    for (const reason of [null, '  ', 'abc']) await expect(counts(session, { cash: 50 }, reason)).rejects.toSatisfy(hasCode('FA431'));
    for (const bad of [{}, { cash: -1 }, { cash: '50' }, { cash: 1.234 }, { agreement: 1 }]) await expect(counts(session, bad, 'Contei de novo')).rejects.toSatisfy(hasCode('FA005'));
    await expect(counts(session, { cash: 50 }, 'Contei de novo', viewer)).rejects.toSatisfy(hasCode('FA002'));
    await counts(session, { cash: 50, pix: 10 }, 'Contei de novo');
    let info = await detail(session);
    expect(info.counts[0]).toEqual({ method: 'cash', counted: 50, original: 45, expected: 50, difference: 0, breakdown: null });
    expect(info.alerts).toEqual([]);
    expect(info.history[0]).toMatchObject({ kind: 'count_changed', reason: 'Contei de novo', detail: { cash: { from: 45, to: 50 } } });
    await expect(ownerPool.query('UPDATE cash_session_count SET counted = 1 WHERE cash_session_id = $1', [session])).rejects.toSatisfy(hasCode('FA104'));

    await expect(finish(session, viewer)).rejects.toSatisfy(hasCode('FA002'));
    await finish(session);
    expect([await state('open'), await state('review'), await state('closed')]).toEqual([false, false, true]);
    await expect(finish(session)).rejects.toSatisfy(hasCode('FA429'));
    await expect(counts(session, { cash: 1 }, 'Outro motivo')).rejects.toSatisfy(hasCode('FA429'));
    await expect(change(session, 'sale', sold.payments[0].id, { formId: await form('cash') })).rejects.toSatisfy(hasCode('FA429'));
    await expect(reopen(session, '')).rejects.toSatisfy(hasCode('FA431'));
    await reopen(session, 'Faltou uma sangria');
    info = await detail(session);
    expect([info.status, info.reviewed_at]).toEqual(['closed', null]);
    expect(info.history.map((h) => h.kind)).toEqual(['reopened', 'reviewed', 'count_changed']);
    // Reaberta a conferência, o PDV continua com o caixa fechado.
    expect(codes(await push(a.terminal1, [['cash_movement', movement(session)]]))).toEqual([['conflict', 'FA996']]);
  });

  it('quem só vê as vendas consulta sem mudar; outro grupo não vê', async () => {
    const session = await openSession(0);
    expect((await detail(session, viewer)).can_review).toBe(false);
    expect((await detail(session)).can_review).toBe(true);
    expect(await detail(session, b.admin)).toBeNull();
    await close(session);
    await finish(session);
    expect(await query(viewer, 'SELECT kind FROM v_cash_session_event WHERE cash_session_id = $1', [session])).toEqual([{ kind: 'reviewed' }]);
    expect(await query(b.admin, 'SELECT kind FROM v_cash_session_event WHERE cash_session_id = $1', [session])).toEqual([]);
  });
});

describe('formas fora do fechamento', () => {
  // Cada teste cria as formas dele; no fim, tudo volta a fazer parte.
  const inside = (ids, value) => ownerPool.query('UPDATE payment_form SET in_cash_closing = $2 WHERE id = ANY ($1)', [ids, value]);
  const newForm = async (kind) => (await query(a.admin, 'SELECT app.save_payment_form(NULL, $1::jsonb) AS id', [JSON.stringify({ name: `Forma ${tag()}`, kind })]))[0].id;
  const outside = async (ids, fn) => {
    await inside(ids, false);
    try { return await fn(); } finally { await inside(ids, true); }
  };
  const closeOnly = (session, values, more = {}) => push(a.terminal1, [['cash_session_close', {
    cash_session_id: session, closed_by: operator.id, closed_at: iso(), counts: values, note: null, ...more,
  }]]);
  const methods = (info) => info.counts.map((c) => c.method);

  it('a venda dividida mostra só a parte controlada, a toda de fora some, e tudo soma igual', async () => {
    const [visa, elo] = [await form('credit_card'), await newForm('credit_card')];
    const pix = await form('pix');
    await outside([elo, pix], async () => {
      const session = await openSession(100);
      const split = sale(session, [{ method: 'cash', amount: 50 }, { method: 'pix', amount: 30, payment_form_id: pix }]);
      const cards = sale(session, [{ method: 'credit_card', amount: 20, payment_form_id: visa }, { method: 'credit_card', amount: 7, payment_form_id: elo }]);
      const hidden = sale(session, [{ method: 'credit_card', amount: 9, payment_form_id: elo }]);
      // Sem a forma guardada vale o tipo: o PIX inteiro está de fora.
      const plainPix = sale(session, [{ method: 'pix', amount: 11 }]);
      const gone = sale(session, [{ method: 'pix', amount: 12, payment_form_id: pix }]);
      await apply([['sale', split], ['sale', cards], ['sale', hidden], ['sale', plainPix], ['sale', gone]]);
      await cancel(gone);

      expect(await expected(session)).toEqual({ cash: 150, credit_card: 20, debit_card: 0 });
      const info = await detail(session);
      expect(info.totals).toEqual({ cash: 150, credit_card: 20 });
      expect(sums(info)).toEqual(info.totals);
      expect(info.outside_methods).toEqual(['pix']);
      expect(info.outside_forms.sort()).toEqual([elo, pix].sort());
      expect(info.entries.filter((e) => e.sale_id).map((e) => e.sale_id).sort()).toEqual([split.id, cards.id].sort());
      expect(info.entries.find((e) => e.sale_id === split.id)).toMatchObject({ total: 50, lines: [expect.objectContaining({ method: 'cash', amount: 50 })] });
      const listed = (await query(a.admin, "SELECT * FROM app.list_cash_sessions(NULL, NULL, NULL, 'open')")).find((row) => row.id === session);
      expect(listed).toMatchObject({ totals: info.totals, outside_methods: ['pix'] });

      // A troca é só entre formas que fazem parte.
      for (const target of [pix, elo]) {
        await expect(change(session, 'sale', cards.payments[0].id, { formId: target })).rejects.toSatisfy(hasCode('FA433'));
      }
      await expect(change(session, 'sale', cards.payments[1].id, { formId: visa })).rejects.toSatisfy(hasCode('FA433'));
      await change(session, 'sale', cards.payments[0].id, { formId: await form('debit_card') });
      expect(await expected(session)).toEqual({ cash: 150, credit_card: 0, debit_card: 20 });
    });
  });

  it('ao fechar, o que ficou de fora é gravado: mudar o cadastro depois não mexe no caixa', async () => {
    const pix = await form('pix');
    const debit = await form('debit_card');
    const session = await openSession(0);
    await apply([['sale', sale(session, [{ method: 'cash', amount: 10 }, { method: 'pix', amount: 5, payment_form_id: pix }, { method: 'debit_card', amount: 4, payment_form_id: debit }])]]);
    // PDV antigo: manda os quatro valores, e o do tipo de fora é ignorado.
    await outside([pix], async () => expect(codes(await closeOnly(session, { cash: 10, credit_card: 0, debit_card: 4, pix: 99 }))).toEqual([['applied', null]]));
    const before = await detail(session);
    expect(methods(before)).toEqual(['cash', 'credit_card', 'debit_card']);
    expect(before.alerts).toEqual([]);
    expect(before.totals).toEqual({ cash: 10, debit_card: 4 });
    // Agora o PIX voltou a fazer parte e o débito saiu: o caixa fechado continua igual.
    await outside([debit], async () => expect(await detail(session)).toEqual(before));
  });

  it('só dinheiro: o PDV manda só o dinheiro e o caixa fecha sem diferença', async () => {
    const forms = (await ownerPool.query("SELECT id FROM payment_form WHERE economic_group_id = $1 AND kind <> 'cash' AND deleted_at IS NULL", [a.group.id])).rows.map((r) => r.id);
    await outside(forms, async () => {
      const session = await openSession(100);
      const sold = sale(session, [{ method: 'debit_card', amount: 20 }]);
      await apply([['sale', sold], ['sale_return', refund(session, sold, 20, 'credit')]]);
      expect(codes(await closeOnly(session, { cash: 100 }))).toEqual([['applied', null]]);
      const info = await detail(session);
      expect(methods(info)).toEqual(['cash']);
      expect(info.totals).toEqual({ cash: 100 });
      expect(info.entries.map((e) => e.kind)).toEqual(['opening']);
      expect(info.alerts).toEqual([]);
    });
  });

  it('PDV com cadastro antigo: o tipo que não veio fica fora só daquele caixa, sem inventar zero', async () => {
    const session = await openSession(0);
    await apply([['sale', sale(session, [{ method: 'cash', amount: 10 }, { method: 'pix', amount: 5 }])]]);
    expect(codes(await closeOnly(session, { cash: 10, credit_card: 0 }))).toEqual([['applied', null]]);
    const info = await detail(session);
    expect(methods(info)).toEqual(['cash', 'credit_card']);
    expect(info.outside_methods.sort()).toEqual(['debit_card', 'pix']);
    expect(info.alerts).toEqual([]);
    // Sem o dinheiro ou com um tipo desconhecido, recusa.
    const other = await openSession(0);
    for (const bad of [{ pix: 0 }, { cash: 0, agreement: 0 }, {}]) expect((await closeOnly(other, bad))[0].code).toBe('FA995');
  });

  it('forma inativa não segura o tipo no fechamento', async () => {
    const [pix, old] = [await form('pix'), await newForm('pix')];
    await ownerPool.query('UPDATE payment_form SET active = false WHERE id = $1', [old]);
    await outside([pix], async () => expect((await detail(await openSession(0))).outside_methods).toEqual(['pix']));
  });
});

describe('contagem por cédulas e moedas', () => {
  const closeCounting = async (cash, breakdown) => {
    const session = await openSession(0);
    expect(codes(await push(a.terminal1, [['cash_session_close', {
      cash_session_id: session, closed_by: operator.id, closed_at: iso(), counts: { cash, credit_card: 0, debit_card: 0, pix: 0 }, note: null, cash_breakdown: breakdown,
    }]]))).toEqual([['applied', null]]);
    return (await detail(session)).counts[0];
  };

  it('fica gravada quando soma o dinheiro informado; fora disso o caixa fecha sem ela', async () => {
    expect(await closeCounting(102.05, { 5000: 2, 100: 2, 5: 1 })).toMatchObject({ counted: 102.05, breakdown: { 5000: 2, 100: 2, 5: 1 } });
    for (const bad of [{ 5000: 1 }, { 300: 1 }, { 100: 1.5 }, { 100: '1' }, { 100: 1, 200: 0 }, {}, [], 'x', null]) {
      expect(await closeCounting(1, bad), JSON.stringify(bad)).toMatchObject({ counted: 1, breakdown: null });
    }
    expect((await ownerPool.query('SELECT id FROM cash_session_count WHERE breakdown IS NOT NULL LIMIT 1')).rows).toHaveLength(1);
    await expect(ownerPool.query("UPDATE cash_session_count SET breakdown = NULL WHERE breakdown IS NOT NULL")).rejects.toSatisfy(hasCode('FA104'));
  });
});
