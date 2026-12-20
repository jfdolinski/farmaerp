import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Painel: por que o faturamento mudou, mesmas lojas, normal esperado (mediana do mesmo dia da semana
// nas 8 semanas anteriores, com o sinal) e recordes.

let a;
let b;
let operator;
let session;
let session2;
let product;
let today;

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
const asUser = (user, fn) => committed((c) => setUser(c, user.id), fn);
const refresh = () =>
  committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dashboard', true)"), (c) => c.query('SELECT app.refresh_dashboard()'));
const dashboard = (from, to, filters = {}) =>
  asUser(a.admin, async (c) => (await c.query('SELECT app.dashboard($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);
const insights = (user, from, to, filters = {}) =>
  asUser(user, async (c) => (await c.query('SELECT app.dashboard_insights($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);

let sequence = 0;
let saleNumber = 0;
async function push(terminal, kind, payload) {
  sequence += 1;
  const results = await committed((c) => setTerminal(c, terminal.id), async (c) =>
    (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([{ id: uuidV7(), sequence, kind, payload }])])).rows[0].r.results);
  expect(results[0]).toEqual(expect.objectContaining({ status: 'applied' }));
}
/** Venda de [quantity] unidades a [price], com [discount] de desconto, em dinheiro, no instante [soldAt]. */
function sell(price, soldAt, { quantity = 1, discount = 0, terminal = a.terminal1, cash = session } = {}) {
  saleNumber += 1;
  const subtotal = quantity * price;
  return push(terminal, 'sale', {
    id: uuidV7(), number: saleNumber, cash_session_id: cash, operator_id: operator.id, customer_id: null, sold_at: soldAt, fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity, unit_price: price, discount, total: subtotal - discount }],
    payments: [{ id: uuidV7(), method: 'cash', amount: subtotal - discount, change: 0 }],
    subtotal, discount_total: discount, total: subtotal - discount,
  });
}
/** O dia [n] dias atrás (no fuso do Brasil). */
const dateOf = (n) => {
  const date = new Date(`${today}T12:00:00-03:00`);
  date.setUTCDate(date.getUTCDate() - n);
  return date.toISOString().slice(0, 10);
};
/** O instante (em UTC, como o PDV envia) da hora [time] do Brasil no dia [day]. */
const at = (day, time) => new Date(`${day}T${time}-03:00`).toISOString();

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'OPERADOR DE CAIXA'", [a.group.id])).rows[0].id;
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador análise ${tag()}`])).rows[0];
  for (const branch of [a.branch1, a.branch2]) {
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role, branch.id]);
  }
  product = await asUser(a.admin, async (c) => {
    const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto análise ${tag()}`, barcode: gtin() })])).rows[0].id;
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [id]);
    return id;
  });
  session = uuidV7();
  await push(a.terminal1, 'cash_session_open', { id: session, operator_id: operator.id, opened_at: at(dateOf(80), '08:00:00'), opening_float: 0 });
  session2 = uuidV7();
  await push(a.terminal2, 'cash_session_open', { id: session2, operator_id: operator.id, opened_at: at(dateOf(80), '08:00:00'), opening_float: 0 });

  // Há 3 dias: 2 vendas de 1 item a R$ 10 (R$ 20). Há 2 dias: 3 vendas de 2 itens a R$ 12 com R$ 4 de desconto (R$ 60).
  for (let i = 0; i < 2; i += 1) await sell(10, at(dateOf(3), '12:00:00'));
  for (let i = 0; i < 3; i += 1) await sell(12, at(dateOf(2), '12:00:00'), { quantity: 2, discount: 4 });
  // O mesmo dia da semana de "há 2 dias" nas semanas anteriores: R$ 100, R$ 50 e R$ 80, uma venda cada.
  await sell(100, at(dateOf(9), '12:00:00'));
  await sell(50, at(dateOf(16), '12:00:00'));
  await sell(80, at(dateOf(23), '12:00:00'));
  // Hoje: R$ 10. Há uma semana: R$ 30 logo depois da meia-noite e R$ 500 no último minuto do dia.
  await sell(10, new Date().toISOString());
  await sell(30, at(dateOf(7), '00:00:01'));
  await sell(500, at(dateOf(7), '23:59:58'));
  // A filial 2 começou a vender ontem.
  await sell(70, at(dateOf(1), '12:00:00'), { terminal: a.terminal2, cash: session2 });
  await refresh();
});
afterAll(closePools);

describe('painel: por que mudou, mesmas lojas, normal esperado e recordes', () => {
  it('por que mudou: a diferença repartida em vendas, itens por venda, preço e desconto, fechando no centavo', async () => {
    const d = await dashboard(dateOf(2), dateOf(2));
    expect(d.cards.revenue).toEqual({ current: 60, previous: 20 });
    // +1 venda de R$ 10; +1 item por venda em 3 vendas; +R$ 2 por item em 6 itens; o desconto tira R$ 12.
    expect(d.drivers).toEqual({ change: 40, sales: 10, items: 30, price: 12, discount: -12 });
    expect(d.drivers.sales + d.drivers.items + d.drivers.price + d.drivers.discount).toBe(d.drivers.change);
    // Sem venda de um dos lados não há o que repartir.
    expect((await dashboard(dateOf(3), dateOf(3))).drivers).toBeNull();
  });

  it('mesmas lojas: a filial que começou a vender depois do início da comparação sai dos dois lados', async () => {
    const all = await dashboard(dateOf(1), dateOf(1));
    expect(all.cards.revenue).toEqual({ current: 70, previous: 60 });
    expect(all.same_stores).toEqual({ on: false, excluded: [] });
    const same = await dashboard(dateOf(1), dateOf(1), { same_stores: true });
    expect(same.cards.revenue).toEqual({ current: 0, previous: 60 });
    expect(same.same_stores).toEqual({ on: true, excluded: [a.branch2.name] });
    expect(same.can_sales).toBe(true);
    // Hoje contra ontem: a filial 2 já vendia ontem e fica.
    expect((await dashboard(today, today, { same_stores: true })).same_stores).toEqual({ on: true, excluded: [] });
    await expect(dashboard(today, today, { same_stores: 'talvez' })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('normal esperado: a mediana do mesmo dia da semana nas 8 semanas anteriores, com o sinal', async () => {
    const d = await insights(a.admin, dateOf(3), dateOf(2));
    // Só o dia que tem normal entra na soma.
    expect(d.normal.days).toBe(1);
    expect(d.normal.revenue).toEqual({ current: 60, expected: 80, status: 'bad' });
    expect(d.normal.sales).toEqual({ current: 3, expected: 1, status: 'good' });
    expect(d.normal.avg_ticket).toEqual({ current: 20, expected: 80, status: 'bad' });
    expect(d.normal.daily).toEqual([
      { day: dateOf(3), revenue: 20, expected: null, status: null },
      { day: dateOf(2), revenue: 60, expected: 80, status: 'bad' },
    ]);
    // Hoje: os dias de comparação entram só até a hora da última atualização (a venda do fim do dia fica de fora).
    const now = await insights(a.admin, today, today, { branch: a.branch1.id });
    expect(now.normal.revenue).toEqual({ current: 10, expected: 30, status: 'bad' });
    expect(now.now).toMatch(/^\d\d:\d\d$/);
    // O dia de uma semana atrás, inteiro, não tem amostra.
    expect((await insights(a.admin, dateOf(7), dateOf(7))).normal).toEqual(expect.objectContaining({ days: 0, revenue: { current: 0, expected: null, status: null } }));
    const signal = async (current, expected) => (await ownerPool.query('SELECT app.dashboard_signal($1, $2) AS s', [current, expected])).rows[0].s;
    expect([await signal(95, 100), await signal(94.99, 100), await signal(85, 100), await signal(84.99, 100), await signal(1, 0), await signal(1, null)])
      .toEqual(['good', 'warn', 'warn', 'bad', null, null]);
  });

  it('recordes: melhor dia, melhor hora e melhor semana, e quanto hoje e a semana já fizeram', async () => {
    const d = await insights(a.admin, today, today, { branch: a.branch1.id });
    expect(d.records.day).toEqual({ day: dateOf(7), revenue: 530 });
    expect(d.records.hour).toEqual({ day: dateOf(7), hour: 23, revenue: 500 });
    expect(d.records.week.revenue).toBeGreaterThanOrEqual(530);
    expect(new Date(`${d.records.week.week}T12:00:00Z`).getUTCDay()).toBe(1);
    expect(d.records.today).toBe(10);
    expect(d.records.this_week).toBeGreaterThanOrEqual(10);
    // Filial sem venda: sem recorde.
    expect((await insights(a.admin, today, today, { branch: a.branchFree.id })).records).toEqual({ day: null, hour: null, week: null, today: 0, this_week: 0 });
  });

  it('outro grupo, quem não vê vendas e entradas inválidas', async () => {
    expect((await insights(b.admin, today, today)).records.day).toBeNull();
    await expect(insights(operator, today, today)).rejects.toSatisfy(hasCode('FA002'));
    await expect(insights(a.admin, today, dateOf(1))).rejects.toSatisfy(hasCode('FA620'));
    await expect(insights(a.admin, today, today, { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(insights(a.admin, today, today, { origin: 'todas' })).rejects.toSatisfy(hasCode('FA005'));
  });
});
