import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Hábitos do usuário no PDV: a ordem das formas de pagamento pelo uso dele nos últimos 30 dias,
// calculada uma vez por dia pela rotina da API e descida com os dados do usuário.
let a;
let product;
const tag = () => randomBytes(3).toString('hex');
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
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), async (c) => (await c.query(sql, params)).rows);
let sequence = 0;
const push = (terminal, entries) => committed((c) => setTerminal(c, terminal.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

// Operador com o turno aberto num terminal próprio do teste.
async function cashier(terminal) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [user.id, role.id]);
  const session = uuidV7();
  const [opened] = await push(terminal, [['cash_session_open', { id: session, operator_id: user.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened.status).toBe('applied');
  return { user, session, terminal };
}
let saleNumber = 700000 + randomInt(90000);
async function sell(who, payments) {
  saleNumber += 1;
  const total = payments.length * 10;
  const [result] = await push(who.terminal, [['sale', {
    id: uuidV7(), number: saleNumber, cash_session_id: who.session, operator_id: who.user.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity: payments.length, unit_price: 10, discount: 0, total }],
    payments: payments.map((form) => ({ id: uuidV7(), amount: 10, method: form.kind, payment_form_id: form.id })),
    subtotal: total, discount_total: 0, total,
  }]]);
  expect(result).toMatchObject({ status: 'applied' });
}
// Venda com descontos manuais: cada item é [desconto em R$, forma usada]; devolve os ids dos itens.
async function sellDiscounts(who, lines) {
  saleNumber += 1;
  const items = lines.map(([discount, mode], index) => ({
    id: uuidV7(), line: index + 1, product_id: product, quantity: 1, unit_price: 10, discount, total: 10 - discount,
    ...(mode === undefined ? {} : { discount_mode: mode }),
  }));
  const total = items.reduce((sum, item) => sum + item.total, 0);
  const discountTotal = items.reduce((sum, item) => sum + item.discount, 0);
  const [result] = await push(who.terminal, [['sale', {
    id: uuidV7(), number: saleNumber, cash_session_id: who.session, operator_id: who.user.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: new Date().toISOString(), fiscal_model: '65', items,
    payments: [{ id: uuidV7(), amount: total, method: 'cash' }],
    subtotal: items.length * 10, discount_total: discountTotal, total,
  }]]);
  expect(result).toMatchObject({ status: 'applied' });
  return items.map((item) => item.id);
}
const forms = async () => Object.fromEntries((await ownerPool.query(
  'SELECT id, kind, name, position FROM payment_form WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id],
)).rows.map((f) => [f.kind === 'credit_card' && f.name !== 'Cartão de crédito' ? f.name : f.kind, f]));
const compute = async (offsetDays = 0) =>
  (await ownerPool.query("SELECT app.compute_user_pdv_habits(now() + make_interval(days => $1)) AS n", [offsetDays])).rows[0].n;
const habitOf = async (userId) => (await ownerPool.query('SELECT * FROM user_pdv_habit WHERE user_id = $1 AND deleted_at IS NULL', [userId])).rows[0];
const habitsData = async (userId) => (await ownerPool.query(
  "SELECT d.data -> 'habits' AS habits FROM app.pdv_user_data($1, ARRAY[$2]::uuid[]) d", [a.branch1.id, userId],
)).rows[0].habits;

beforeAll(async () => {
  ({ a } = await createFixtures());
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto hábito ${tag()}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [product]);
});
afterAll(closePools);

describe('ordem das formas de pagamento pelo uso', () => {
  it('mais usada primeiro, por pessoa; desce com os dados dela; sem uso, lista vazia (ordem da retaguarda)', async () => {
    const ana = await cashier(a.terminal1);
    const f = await forms();
    expect(await habitsData(ana.user.id)).toEqual({ payment_order: [], discount_mode: null });
    await sell(ana, [f.pix, f.pix]);
    await sell(ana, [f.pix]);
    await sell(ana, [f.credit_card, f.cash]);
    await sell(ana, [f.credit_card]);
    expect(await compute()).toBeGreaterThanOrEqual(1);
    expect((await habitOf(ana.user.id)).payment_order).toEqual([f.pix.id, f.credit_card.id, f.cash.id]);
    expect(await habitsData(ana.user.id)).toEqual({ payment_order: [f.pix.id, f.credit_card.id, f.cash.id], discount_mode: null });
  });

  it('empate segue a ordem da retaguarda; forma desativada sai; sem mudança não grava de novo; depois de 30 dias esvazia', async () => {
    const bia = await cashier(a.terminal2);
    const f = await forms();
    // Uma de cada: empate, vale a posição (dinheiro 10, débito 30, PIX 40).
    await sell(bia, [f.pix, f.debit_card, f.cash]);
    await compute();
    const first = await habitOf(bia.user.id);
    expect(first.payment_order).toEqual([f.cash.id, f.debit_card.id, f.pix.id]);
    // Rodar de novo sem venda nova: nada muda (não desce de novo à toa).
    await compute();
    expect((await habitOf(bia.user.id)).version).toBe(first.version);
    // Forma desativada na retaguarda sai da ordem.
    await asUser(a.admin, 'SELECT app.save_payment_form($1, $2::jsonb)', [f.debit_card.id, JSON.stringify({ name: f.debit_card.name, kind: 'debit_card', position: 30, active: false })]);
    try {
      await compute();
      expect((await habitOf(bia.user.id)).payment_order).toEqual([f.cash.id, f.pix.id]);
    } finally {
      await asUser(a.admin, 'SELECT app.save_payment_form($1, $2::jsonb)', [f.debit_card.id, JSON.stringify({ name: f.debit_card.name, kind: 'debit_card', position: 30, active: true })]);
    }
    // Daqui a 31 dias as vendas de hoje ficam fora da conta: volta à ordem da retaguarda.
    await compute(31);
    expect((await habitOf(bia.user.id)).payment_order).toEqual([]);
    await compute();
  });

  it('a pessoa é marcada para descer aos PDVs quando a ordem muda', async () => {
    const caio = await cashier(a.terminal1);
    const f = await forms();
    const mark = async () => (await ownerPool.query(
      "SELECT xid::text FROM sync_change WHERE entity = 'user' AND entity_id = $1 AND deleted_at IS NULL", [caio.user.id],
    )).rows.map((r) => r.xid);
    await sell(caio, [f.pix]);
    const before = await mark();
    await compute();
    const after = await mark();
    expect(after).toHaveLength(1);
    expect(after).not.toEqual(before);
  });
});

describe('rotina diária', () => {
  const asWorker = (worker) => committed(
    (c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]),
    async (c) => (await c.query('SELECT app.refresh_user_pdv_habits() AS n')).rows[0].n,
  );

  it('só a rotina dos hábitos chama; roda uma vez por dia e registra', async () => {
    await expect(asUser(a.admin, 'SELECT app.refresh_user_pdv_habits()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asWorker('dashboard')).rejects.toSatisfy(hasCode('FA002'));
    await ownerPool.query("UPDATE user_pdv_habit_run SET deleted_at = now() WHERE day = (now() AT TIME ZONE 'America/Sao_Paulo')::date AND deleted_at IS NULL");
    const first = await asWorker('habits');
    expect(first).not.toBeNull();
    expect(await asWorker('habits')).toBeNull();
    const runs = (await ownerPool.query(
      "SELECT changed_users FROM user_pdv_habit_run WHERE day = (now() AT TIME ZONE 'America/Sao_Paulo')::date AND deleted_at IS NULL",
    )).rows;
    expect(runs).toEqual([{ changed_users: first }]);
  });

  it('as tabelas não abrem para a aplicação; pessoa da escolha não muda', async () => {
    for (const table of ['user_pdv_habit', 'user_pdv_habit_run']) {
      const client = await appPool.connect();
      try {
        await client.query('BEGIN');
        await setUser(client, a.admin.id);
        await expect(client.query(`SELECT * FROM ${table}`), table).rejects.toThrow(/permission denied/);
      } finally {
        await client.query('ROLLBACK');
        client.release();
      }
    }
    const someone = (await ownerPool.query('SELECT user_id FROM user_pdv_habit WHERE deleted_at IS NULL LIMIT 1')).rows[0];
    await expect(ownerPool.query('UPDATE user_pdv_habit SET user_id = $1 WHERE user_id = $2', [a.admin.id, someone.user_id])).rejects.toThrow();
  });
});

describe('forma de lançar o desconto', () => {
  it('fica no item com desconto manual; sem desconto ou forma desconhecida, fica vazia', async () => {
    const dani = await cashier(a.terminal1);
    const ids = await sellDiscounts(dani, [[1, 'final_price'], [0, 'percent'], [2, 'outra'], [1.5, undefined]]);
    const modes = (await ownerPool.query('SELECT id, discount_mode FROM sale_item WHERE id = ANY($1::uuid[])', [ids])).rows;
    expect(ids.map((id) => modes.find((m) => m.id === id).discount_mode)).toEqual(['final_price', null, null, null]);
    // Fato da venda: a forma gravada não muda depois.
    await expect(ownerPool.query("UPDATE sale_item SET discount_mode = 'amount' WHERE id = $1", [ids[0]])).rejects.toThrow(/não pode ser alterado/);
  });

  it('a mais usada nos 30 dias vai para os hábitos e desce com a pessoa; empate fica no percentual; sem uso volta a vazio', async () => {
    const edu = await cashier(a.terminal2);
    await sellDiscounts(edu, [[1, 'final_price'], [1, 'final_price'], [1, 'amount']]);
    await compute();
    expect((await habitOf(edu.user.id)).discount_mode).toBe('final_price');
    expect((await habitsData(edu.user.id)).discount_mode).toBe('final_price');
    // Sem venda nova, nada muda (não desce de novo).
    const version = (await habitOf(edu.user.id)).version;
    await compute();
    expect((await habitOf(edu.user.id)).version).toBe(version);

    const fabi = await cashier(a.terminal1);
    await sellDiscounts(fabi, [[1, 'amount'], [1, 'percent']]);
    await compute();
    expect((await habitOf(fabi.user.id)).discount_mode).toBe('percent');
    expect((await habitOf(fabi.user.id)).payment_order).toHaveLength(0);

    await compute(31);
    expect((await habitOf(edu.user.id)).discount_mode).toBeNull();
    await compute();
  });
});
