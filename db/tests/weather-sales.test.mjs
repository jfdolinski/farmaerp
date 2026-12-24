import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Clima e vendas: 56 dias de venda com clima na filial 1. Dia par (contado de hoje para trás) chove
// 20 mm; a máxima roda entre 15°, 22° e 30°. Cada dia da semana tem 4 dias de chuva e 4 secos.
// Categoria "guarda-chuva": R$ 50 no seco e R$ 100 na chuva (dobra). Categoria "passeio": R$ 400 no
// seco e R$ 200 na chuva (metade). Total: R$ 450 no seco e R$ 300 na chuva; esperado R$ 375.

let a;
let b;
let today;
let umbrella;
let stroll;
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
const board = (user, filters = {}) =>
  asUser(user, async (c) => (await c.query('SELECT app.dashboard_weather_sales($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x);
const dateOf = (n) => {
  const date = new Date(`${today}T12:00:00-03:00`);
  date.setUTCDate(date.getUTCDate() - n);
  return date.toISOString().slice(0, 10);
};
const rainy = (n) => n % 2 === 0;
const maxOf = (n) => [15, 22, 30][n % 3];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;

  // Estação só deste teste, no meio do Atlântico; as de rodadas anteriores saem de cena.
  await ownerPool.query('UPDATE weather_station SET operating = false WHERE operating AND latitude BETWEEN -49 AND -47 AND longitude = -10');
  const station = (await ownerPool.query(
    "INSERT INTO weather_station (code, name, state, latitude, longitude) VALUES ($1, 'ESTAÇÃO VENDAS', 'PR', -48.05, -10) RETURNING id", [`V${tag().toUpperCase()}`])).rows[0].id;
  await ownerPool.query('UPDATE branch SET latitude = -48, longitude = -10, attendance_radius_m = 100 WHERE id = $1', [a.branch1.id]);
  for (let n = 1; n <= 56; n += 1) {
    await ownerPool.query('INSERT INTO weather_day (weather_station_id, day, rain_mm, temp_min, temp_avg, temp_max) VALUES ($1, $2, $3, 10, 12, $4)',
      [station, dateOf(n), rainy(n) ? 20 : 0, maxOf(n)]);
  }

  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'OPERADOR DE CAIXA'", [a.group.id])).rows[0].id;
  const operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador clima ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role, a.branch1.id]);
  const product = async (name) => {
    // O produto fica no nível 3; o quadro agrupa pelo nível 2.
    const insert = async (parent, level, label) => (await ownerPool.query(
      'INSERT INTO product_category (economic_group_id, parent_id, level, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, parent, level, `${label} ${tag().toUpperCase()}`])).rows[0].id;
    const category = await insert(await insert(null, 1, `DEPARTAMENTO ${name}`), 2, name);
    const sub = await insert(category, 3, `SUB ${name}`);
    const id = await asUser(a.admin, async (c) => {
      const created = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${name} ${tag()}`, barcode: gtin() })])).rows[0].id;
      await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [created]);
      return created;
    });
    await ownerPool.query('UPDATE product SET category_id = $2 WHERE id = $1', [id, sub]);
    return { id, category };
  };
  umbrella = await product('GUARDA-CHUVA');
  stroll = await product('PASSEIO');

  const cash = uuidV7();
  let sequence = 0;
  const events = [['cash_session_open', { id: cash, operator_id: operator.id, opened_at: new Date(`${dateOf(60)}T08:00:00-03:00`).toISOString(), opening_float: 0 }]];
  for (let n = 1; n <= 56; n += 1) {
    const lines = [[umbrella.id, rainy(n) ? 100 : 50], [stroll.id, rainy(n) ? 200 : 400]];
    const total = lines.reduce((sum, [, value]) => sum + value, 0);
    events.push(['sale', {
      id: uuidV7(), number: n, cash_session_id: cash, operator_id: operator.id, customer_id: null,
      sold_at: new Date(`${dateOf(n)}T12:00:00-03:00`).toISOString(), fiscal_model: '65',
      items: lines.map(([productId, value], i) => ({ id: uuidV7(), line: i + 1, product_id: productId, quantity: 1, unit_price: value, discount: 0, total: value })),
      payments: [{ id: uuidV7(), method: 'cash', amount: total, change: 0 }], subtotal: total, discount_total: 0, total,
    }]);
  }
  const list = events.map(([kind, payload]) => ({ id: uuidV7(), sequence: (sequence += 1), kind, payload }));
  const results = await committed((c) => setTerminal(c, a.terminal1.id), async (c) =>
    (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(list)])).rows[0].r.results);
  for (const result of results) expect(result).toEqual(expect.objectContaining({ status: 'applied' }));
  await refresh();
}, 120_000);
afterAll(closePools);

describe('clima e vendas no painel', () => {
  it('mostra o efeito da chuva e da temperatura já sem o dia da semana', async () => {
    const data = await board(a.admin);
    expect(data).toMatchObject({ from: dateOf(56), to: dateOf(1), days: 56, enough: true });
    expect(data.rain).toEqual([
      { key: 'dry', days: 28, revenue_avg: 450, pct: 20 },
      { key: 'rain', days: 28, revenue_avg: 300, pct: -20 },
      { key: 'heavy', days: 28, revenue_avg: 300, pct: -20 },
    ]);
    // A temperatura não mexe na venda deste cenário: a chuva está espalhada por igual nas três faixas.
    expect(data.temp.map((t) => t.key)).toEqual(['cold', 'mild', 'hot']);
    expect(data.temp.reduce((sum, t) => sum + t.days, 0)).toBe(56);
    for (const t of data.temp) expect(Math.abs(t.pct)).toBeLessThan(6);
  });

  it('por categoria, só as que mudam com o clima, da maior diferença para a menor', async () => {
    const data = await board(a.admin);
    expect(data.categories.map((c) => [c.category_id, c.rain_pct])).toEqual([[umbrella.category, 100], [stroll.category, -50]]);
    for (const c of data.categories) {
      expect(Math.abs(c.cold_pct)).toBeLessThan(15);
      expect(Math.abs(c.hot_pct)).toBeLessThan(15);
    }
  });

  it('sem histórico bastante, não mostra efeito nenhum', async () => {
    // A filial 2 não tem localização: sem clima, sem dias.
    expect(await board(a.admin, { branch: a.branch2.id })).toEqual({ from: null, to: null, days: 0, enough: false, rain: [], temp: [], categories: [] });
    expect(await board(b.admin)).toMatchObject({ days: 0, enough: false });
  });

  it('respeita a permissão de vendas e recusa o filtro inválido', async () => {
    await expect(board(a.noBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(board(b.admin, { branch: a.branch1.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(board(a.admin, { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(board(a.admin, { origin: 'outra' })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('o alerta de vendas traz a chuva e a máxima do dia, quando já há clima', async () => {
    await ownerPool.query('INSERT INTO sales_alert (economic_group_id, branch_id, day, hour, so_far, expected) VALUES ($1, $2, $3, 15, 20, 100), ($1, $2, $4, 15, 20, 100)',
      [a.group.id, a.branch1.id, dateOf(2), today]);
    const { alerts } = await asUser(a.admin, async (c) => (await c.query('SELECT app.my_sales_alerts() AS x')).rows[0].x);
    expect(alerts.find((x) => x.day === dateOf(2))).toMatchObject({ pct: -80, rain_mm: 20, temp_max: maxOf(2) });
    // O clima de hoje só chega na madrugada seguinte.
    expect(alerts.find((x) => x.day === today)).toMatchObject({ pct: -80, rain_mm: null, temp_max: null });
  });
});
