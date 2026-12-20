import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Painel: com o que comparar (período anterior, mesmo dia da semana, mesmo dia útil do mês, ano
// passado), o corte "até a mesma hora" e os feriados e dias fechados do período e da comparação.

let a;
let operator;
let session;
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

let sequence = 0;
let saleNumber = 0;
/** Venda de [amount] reais do produto, em dinheiro, no instante [soldAt]. */
async function sell(amount, soldAt) {
  saleNumber += 1;
  sequence += 1;
  const payload = {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, sold_at: soldAt, fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity: 1, unit_price: amount, discount: 0, total: amount }],
    payments: [{ id: uuidV7(), method: 'cash', amount, change: 0 }],
    subtotal: amount, discount_total: 0, total: amount,
  };
  const results = await committed((c) => setTerminal(c, a.terminal1.id), async (c) =>
    (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([{ id: uuidV7(), sequence, kind: 'sale', payload }])])).rows[0].r.results);
  expect(results[0].status).toBe('applied');
}
/** O dia [n] dias atrás (no fuso do Brasil). */
const dateOf = (n) => {
  const date = new Date(`${today}T12:00:00-03:00`);
  date.setUTCDate(date.getUTCDate() - n);
  return date.toISOString().slice(0, 10);
};
/** O dia [day] do mês [back] meses atrás. */
const monthDay = (back, day) => {
  const date = new Date(`${today.slice(0, 8)}01T12:00:00-03:00`);
  date.setUTCMonth(date.getUTCMonth() - back);
  return `${date.toISOString().slice(0, 8)}${String(day).padStart(2, '0')}`;
};
/** O instante (em UTC, como o PDV envia) da hora [time] do Brasil no dia [day]. */
const at = (day, time) => new Date(`${day}T${time}-03:00`).toISOString();

beforeAll(async () => {
  ({ a } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'OPERADOR DE CAIXA'", [a.group.id])).rows[0].id;
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador comparação ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role, a.branch1.id]);
  product = await asUser(a.admin, async (c) => {
    const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto comparação ${tag()}`, barcode: gtin() })])).rows[0].id;
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [id]);
    return id;
  });
  session = uuidV7();
  sequence += 1;
  const opened = await committed((c) => setTerminal(c, a.terminal1.id), async (c) =>
    (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([{ id: uuidV7(), sequence, kind: 'cash_session_open',
      payload: { id: session, operator_id: operator.id, opened_at: at(monthDay(4, 1), '08:00:00'), opening_float: 0 } }])])).rows[0].r.results);
  expect(opened[0]).toEqual(expect.objectContaining({ status: 'applied' }));

  // Hoje (R$ 10), ontem (R$ 80) e há uma semana: R$ 20 logo depois da meia-noite e R$ 40 no fim do dia.
  await sell(10, new Date().toISOString());
  await sell(80, at(dateOf(1), '12:00:00'));
  await sell(20, at(dateOf(7), '00:00:01'));
  await sell(40, at(dateOf(7), '23:59:58'));
  // Três meses atrás a filial abriu nos dias 2, 5 e 9; dois meses atrás, nos dias 3, 4 e 10.
  await sell(100, at(monthDay(3, 2), '10:00:00'));
  await sell(200, at(monthDay(3, 5), '10:00:00'));
  await sell(400, at(monthDay(3, 9), '10:00:00'));
  await sell(1, at(monthDay(2, 3), '10:00:00'));
  await sell(2, at(monthDay(2, 4), '10:00:00'));
  await sell(4, at(monthDay(2, 10), '10:00:00'));
  await refresh();
});
afterAll(closePools);

describe('painel: comparações', () => {
  it('sem escolher, compara com o período imediatamente anterior, por dia inteiro', async () => {
    const d = await dashboard(today, today);
    expect(d.previous).toEqual({ from: dateOf(1), to: dateOf(1) });
    expect(d.compare).toEqual({ requested: 'previous', mode: 'previous', cut: null, cut_day: null });
    expect(d.cards.revenue).toEqual({ current: 10, previous: 80 });
  });

  it('mesmo dia da semana: hoje com o mesmo dia da semana passada; uma semana com a anterior; o mês anda semanas inteiras', async () => {
    const d = await dashboard(today, today, { compare: 'weekday' });
    expect(d.previous).toEqual({ from: dateOf(7), to: dateOf(7) });
    expect(d.cards.revenue).toEqual({ current: 10, previous: 60 });
    expect(d.cards.sales).toEqual({ current: 1, previous: 2 });
    expect(d.daily).toEqual([expect.objectContaining({ day: today, previous_day: dateOf(7), revenue: 10, previous_revenue: 60 })]);
    const week = await dashboard(dateOf(6), today, { compare: 'weekday' });
    expect(week.previous).toEqual({ from: dateOf(13), to: dateOf(7) });
    expect(week.cards.revenue).toEqual({ current: 90, previous: 60 });
    // 10 dias: anda 14, para cada dia cair no mesmo dia da semana.
    const ten = await dashboard(dateOf(9), today, { compare: 'weekday' });
    expect(ten.previous).toEqual({ from: dateOf(23), to: dateOf(14) });
  });

  it('até a mesma hora: o dia de comparação de hoje entra só até a hora da última atualização', async () => {
    const d = await dashboard(today, today, { compare: 'weekday', cut: true });
    expect(d.compare).toEqual({ requested: 'weekday', mode: 'weekday', cut: expect.stringMatching(/^\d\d:\d\d$/), cut_day: dateOf(7) });
    // A venda do fim do dia da semana passada fica de fora.
    expect(d.cards.revenue).toEqual({ current: 10, previous: 20 });
    expect(d.cards.sales).toEqual({ current: 1, previous: 1 });
    expect(d.tables.payments).toEqual([expect.objectContaining({ key: 'cash', current: 10, previous: 20 })]);
    // Na semana, só o dia de comparação de hoje é cortado.
    const week = await dashboard(dateOf(6), today, { compare: 'previous', cut: true });
    expect(week.compare.cut_day).toBe(dateOf(7));
    expect(week.cards.revenue).toEqual({ current: 90, previous: 20 });
    // Período que não termina hoje não tem corte.
    const past = await dashboard(dateOf(1), dateOf(1), { compare: 'weekday', cut: true });
    expect(past.compare.cut).toBeNull();
    expect((await dashboard(dateOf(7), dateOf(7), { cut: true })).cards.revenue.current).toBe(60);
  });

  it('mesmo dia útil do mês: o 1º dia em que a filial abriu com o 1º do mês anterior, e assim por diante', async () => {
    const d = await dashboard(monthDay(2, 1), monthDay(2, 10), { compare: 'business_day' });
    expect(d.compare.mode).toBe('business_day');
    expect(d.previous).toEqual({ from: monthDay(3, 2), to: monthDay(3, 9) });
    expect(d.cards.revenue).toEqual({ current: 7, previous: 700 });
    expect(d.daily.map((p) => p.previous_day)).toEqual([null, null, monthDay(3, 2), monthDay(3, 5), null, null, null, null, null, monthDay(3, 9)]);
    expect(d.daily[3]).toEqual(expect.objectContaining({ day: monthDay(2, 4), revenue: 2, previous_revenue: 200 }));
    // Só o 2º dia útil: compara com o 2º dia útil do mês anterior, contado desde o começo do mês.
    const second = await dashboard(monthDay(2, 4), monthDay(2, 4), { compare: 'business_day' });
    expect(second.previous).toEqual({ from: monthDay(3, 5), to: monthDay(3, 5) });
    expect(second.cards.revenue).toEqual({ current: 2, previous: 200 });
    // Dia em que a filial não abriu não tem com o que comparar.
    const closed = await dashboard(monthDay(2, 5), monthDay(2, 5), { compare: 'business_day' });
    expect(closed.previous).toEqual({ from: null, to: null });
    expect(closed.cards.revenue).toEqual({ current: 0, previous: 0 });
    // Período que cruza meses: vale o mesmo dia da semana.
    const crossing = await dashboard(monthDay(3, 20), monthDay(2, 5), { compare: 'business_day' });
    expect(crossing.compare).toEqual(expect.objectContaining({ requested: 'business_day', mode: 'weekday' }));
  });

  it('ano passado: 52 semanas atrás, no mesmo dia da semana', async () => {
    const d = await dashboard(dateOf(6), today, { compare: 'year' });
    expect(d.previous).toEqual({ from: dateOf(370), to: dateOf(364) });
    expect(d.cards.revenue).toEqual({ current: 90, previous: 0 });
  });

  it('feriados e dias fechados do período e da comparação; comparação inválida', async () => {
    expect((await ownerPool.query("SELECT app.holiday_name('2026-04-03') AS a, app.holiday_name('2026-02-17') AS b, app.holiday_name('2026-06-04') AS c, app.holiday_name('2026-11-20') AS d, app.holiday_name('2023-11-20') AS e, app.holiday_name('2026-12-20') AS f")).rows[0])
      .toEqual({ a: 'SEXTA-FEIRA SANTA', b: 'CARNAVAL', c: 'CORPUS CHRISTI', d: 'CONSCIÊNCIA NEGRA', e: null, f: null });
    const year = Number(today.slice(0, 4)) - 1;
    const natal = await dashboard(`${year}-12-24`, `${year}-12-26`, { compare: 'weekday' });
    expect(natal.notes).toContainEqual({ day: `${year}-12-25`, label: 'NATAL', previous: false });
    await ownerPool.query("INSERT INTO schedule_day (economic_group_id, branch_id, day, closed, note) VALUES ($1, $2, $3, true, 'INVENTÁRIO')", [a.group.id, a.branch1.id, monthDay(3, 5)]);
    const d = await dashboard(monthDay(2, 4), monthDay(2, 4), { compare: 'business_day' });
    expect(d.notes).toContainEqual(expect.objectContaining({ day: monthDay(3, 5), previous: true }));
    await expect(dashboard(today, today, { compare: 'melhor' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(dashboard(today, today, { cut: 'talvez' })).rejects.toSatisfy(hasCode('FA005'));
  });
});
