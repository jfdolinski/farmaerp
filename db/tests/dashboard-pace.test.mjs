import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Painel: melhor, pior e dia típico do período e da comparação; ritmo do dia (curva acumulada de hoje
// sobre a faixa dos dias iguais) e projeção de fechamento do dia e do mês, com a meta.

let a;
let b;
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
const pace = (user, filters = {}) => asUser(user, async (c) => (await c.query('SELECT app.dashboard_pace($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x);

let sequence = 0;
let saleNumber = 0;
async function push(kind, payload) {
  sequence += 1;
  const results = await committed((c) => setTerminal(c, a.terminal1.id), async (c) =>
    (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([{ id: uuidV7(), sequence, kind, payload }])])).rows[0].r.results);
  expect(results[0]).toEqual(expect.objectContaining({ status: 'applied' }));
}
/** Venda de [amount] reais do produto, em dinheiro, no instante [soldAt]. */
function sell(amount, soldAt) {
  saleNumber += 1;
  return push('sale', {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, sold_at: soldAt, fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity: 1, unit_price: amount, discount: 0, total: amount }],
    payments: [{ id: uuidV7(), method: 'cash', amount, change: 0 }],
    subtotal: amount, discount_total: 0, total: amount,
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
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ritmo ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role, a.branch1.id]);
  product = await asUser(a.admin, async (c) => {
    const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ritmo ${tag()}`, barcode: gtin() })])).rows[0].id;
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [id]);
    return id;
  });
  session = uuidV7();
  await push('cash_session_open', { id: session, operator_id: operator.id, opened_at: at(dateOf(80), '08:00:00'), opening_float: 0 });

  // Hoje: R$ 10. Dias iguais (mesmo dia da semana), todos vendidos logo depois da meia-noite, para a
  // conta não depender da hora em que o teste roda: R$ 100, R$ 200 e R$ 300; o de 4 semanas atrás
  // vendeu R$ 50 no começo e R$ 50 no último minuto do dia.
  await sell(10, new Date().toISOString());
  await sell(100, at(dateOf(7), '00:00:01'));
  await sell(200, at(dateOf(14), '00:00:01'));
  await sell(300, at(dateOf(21), '00:00:01'));
  await sell(50, at(dateOf(28), '00:00:01'));
  await sell(50, at(dateOf(28), '23:59:58'));
  // Fora das 8 semanas e em outro dia da semana: não entram nos dias iguais.
  await sell(900, at(dateOf(63), '00:00:01'));
  await sell(40, at(dateOf(1), '00:00:01'));
  await sell(60, at(dateOf(8), '00:00:01'));
  await refresh();
});
afterAll(closePools);

describe('painel: melhor com melhor, ritmo do dia e projeção', () => {
  it('melhor, pior e dia típico do período e da comparação, só entre os dias com venda', async () => {
    // Do dia 21 atrás a ontem: 300, 200, 60, 100 e 40. Comparação (período anterior): 900... fora; só o dia 28 (100).
    const d = await dashboard(dateOf(21), dateOf(1));
    expect(d.extremes.current).toEqual({
      days: 5, best: { day: dateOf(21), revenue: 300 }, worst: { day: dateOf(1), revenue: 40 }, typical: 100,
    });
    expect(d.extremes.previous).toEqual({ days: 1, best: { day: dateOf(28), revenue: 100 }, worst: { day: dateOf(28), revenue: 100 }, typical: 100 });
    // Hoje está pela metade: pode ser o melhor, mas não entra no pior nem no típico.
    const now = await dashboard(dateOf(1), today);
    expect(now.extremes.current).toEqual({ days: 2, best: { day: dateOf(1), revenue: 40 }, worst: { day: dateOf(1), revenue: 40 }, typical: 40 });
    const only = await dashboard(today, today, { compare: 'weekday', cut: true });
    expect(only.extremes.current).toEqual({ days: 1, best: { day: today, revenue: 10 }, worst: null, typical: null });
    // O dia cortado pela hora também está pela metade.
    expect(only.extremes.previous).toEqual({ days: 1, best: { day: dateOf(7), revenue: 100 }, worst: null, typical: null });
    // Sem venda nenhuma.
    const empty = await dashboard(dateOf(5), dateOf(4));
    expect(empty.extremes.current).toEqual({ days: 0, best: null, worst: null, typical: null });
  });

  it('ritmo do dia: hoje sobre a faixa dos dias iguais das últimas 8 semanas', async () => {
    const p = await pace(a.admin);
    expect(p).toEqual(expect.objectContaining({ today, now: expect.stringMatching(/^\d\d:\d\d$/), samples: 4, so_far: 10, typical_day: 150 }));
    // Na primeira hora do dia o normal até agora é proporcional aos minutos: as contas abaixo valem da 1h em diante.
    if (p.now.startsWith('00')) return;
    // Até agora os dias iguais tinham vendido 50, 100, 200 e 300: o normal é 150 e hoje está 140 atrás.
    expect(p.expected).toBe(150);
    expect(p.ahead).toBe(-140);
    expect(p.hours).toHaveLength(24);
    expect(p.hours[0]).toEqual(expect.objectContaining({ hour: 0, low: 50, median: 150, high: 300 }));
    expect(p.hours[23]).toEqual(expect.objectContaining({ hour: 23, low: 100, median: 150, high: 300 }));
    // A curva de hoje vai só até a hora de agora.
    const hour = Number(p.now.slice(0, 2));
    expect(p.hours[hour].today).toBe(10);
    if (hour < 23) expect(p.hours[23].today).toBeNull();
  });

  it('projeção do dia: o que já vendeu mais o que costuma faltar, ajustado pelo ritmo (de metade ao dobro)', async () => {
    const p = await pace(a.admin);
    // Das 23h em diante, a venda das 23:59 do dia igual já conta em parte, conforme os minutos.
    if (p.now.startsWith('00') || p.now.startsWith('23')) return;
    // Faltava 0, 0, 0 e 50 nos dias iguais: mediana 0, faixa de 0 a 12,50; ritmo de hoje no piso (metade).
    expect(p.day).toEqual({ projection: 10, low: 10, high: 16.25 });
  });

  it('projeção do mês com a meta: faixa, % da meta e se deve bater', async () => {
    const before = await pace(a.admin);
    expect(before.month).toEqual(expect.objectContaining({ month: `${today.slice(0, 8)}01`, goal: null, goal_pct: null, goal_status: null }));
    expect(before.month.so_far).toBeGreaterThanOrEqual(10);
    expect(before.month.low).toBeLessThanOrEqual(before.month.projection);
    expect(before.month.projection).toBeLessThanOrEqual(before.month.high);
    expect(before.month.projection).toBeGreaterThanOrEqual(before.month.so_far);
    // Meta impossível: abaixo. Meta de R$ 1: deve bater.
    await asUser(a.admin, (c) => c.query('SELECT app.set_sales_goal($1, $2::date, NULL, $3)', [a.branch1.id, `${today.slice(0, 8)}01`, 900000]));
    const far = await pace(a.admin);
    expect(far.month).toEqual(expect.objectContaining({ goal: 900000, goal_status: 'below' }));
    expect(far.month.goal_pct).toBeLessThan(100);
    await asUser(a.admin, (c) => c.query('SELECT app.set_sales_goal($1, $2::date, NULL, $3)', [a.branch1.id, `${today.slice(0, 8)}01`, 1]));
    expect((await pace(a.admin)).month).toEqual(expect.objectContaining({ goal: 1, goal_status: 'above' }));
  });

  it('filtros, outro grupo e quem não vê vendas', async () => {
    // Filial sem venda: sem dias iguais, sem normal nem projeção do dia.
    const other = await pace(a.admin, { branch: a.branch2.id });
    expect(other).toEqual(expect.objectContaining({ samples: 0, so_far: 0, expected: null, ahead: null, day: null }));
    expect(other.month.projection).toBe(0);
    expect((await pace(b.admin)).so_far).toBe(0);
    await expect(pace(a.admin, { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(pace(a.admin, { origin: 'todas' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(pace(operator)).rejects.toSatisfy(hasCode('FA002'));
  });
});
