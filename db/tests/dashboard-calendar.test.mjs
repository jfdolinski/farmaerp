import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Painel: comparação pelo mesmo dia do mês, calendário da farmácia (dias que costumam vender mais ou
// menos) e alerta de desvio (filial vendendo abaixo do normal para o horário, com aviso no celular).

let a;
let b;
let today;
let holiday;
const ops = {};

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
const asWorker = (fn) =>
  committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dashboard', true)"), fn);
const refresh = () => asWorker((c) => c.query('SELECT app.refresh_dashboard()'));
const dashboard = (user, from, to, filters = {}) =>
  asUser(user, async (c) => (await c.query('SELECT app.dashboard($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)])).rows[0].x);
const calendar = (user, filters = {}) =>
  asUser(user, async (c) => (await c.query('SELECT app.dashboard_calendar($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x);
const myAlerts = (user) => asUser(user, async (c) => (await c.query('SELECT app.my_sales_alerts() AS x')).rows[0].x);
/** A verificação na hora [time] de hoje (a rotina usa a hora de agora). */
const scan = (time) => ownerPool.query('SELECT app.sales_alerts_scan($1::timestamp) AS n', [`${today} ${time}`]);
const alertsOf = async (branch) =>
  (await ownerPool.query('SELECT * FROM sales_alert WHERE branch_id = $1 AND deleted_at IS NULL', [branch.id])).rows;

let sequence = 0;
let saleNumber = 0;
/** Envia os eventos do PDV de uma vez. */
async function push(terminal, events) {
  const list = events.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence, kind, payload };
  });
  const results = await committed((c) => setTerminal(c, terminal.id), async (c) =>
    (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(list)])).rows[0].r.results);
  for (const result of results) expect(result).toEqual(expect.objectContaining({ status: 'applied' }));
}
/** O evento de uma venda de R$ [total] em dinheiro, no instante [soldAt]. */
function sale(group, cash, total, soldAt) {
  saleNumber += 1;
  return ['sale', {
    id: uuidV7(), number: saleNumber, cash_session_id: cash, operator_id: ops[group.group.id].operator, customer_id: null, sold_at: soldAt, fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: ops[group.group.id].product, quantity: 1, unit_price: total, discount: 0, total }],
    payments: [{ id: uuidV7(), method: 'cash', amount: total, change: 0 }],
    subtotal: total, discount_total: 0, total,
  }];
}
/** O dia [n] dias atrás (no fuso do Brasil). */
const dateOf = (n) => {
  const date = new Date(`${today}T12:00:00-03:00`);
  date.setUTCDate(date.getUTCDate() - n);
  return date.toISOString().slice(0, 10);
};
/** O instante (em UTC, como o PDV envia) da hora [time] do Brasil no dia [day]. */
const at = (day, time) => new Date(`${day}T${time}-03:00`).toISOString();

/** Operador, produto e um caixa aberto em cada terminal do grupo. */
async function prepare(group) {
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'OPERADOR DE CAIXA'", [group.group.id])).rows[0].id;
  const operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [group.group.id, `Operador calendário ${tag()}`])).rows[0];
  for (const branch of [group.branch1, group.branch2]) {
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role, branch.id]);
  }
  const product = await asUser(group.admin, async (c) => {
    const id = (await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto calendário ${tag()}`, barcode: gtin() })])).rows[0].id;
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [id]);
    return id;
  });
  ops[group.group.id] = { operator: operator.id, product };
  const cash1 = uuidV7();
  await push(group.terminal1, [['cash_session_open', { id: cash1, operator_id: operator.id, opened_at: at(dateOf(130), '08:00:00'), opening_float: 0 }]]);
  const cash2 = uuidV7();
  await push(group.terminal2, [['cash_session_open', { id: cash2, operator_id: operator.id, opened_at: at(dateOf(130), '08:00:00'), opening_float: 0 }]]);
  return { cash1, cash2 };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const now = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d, app.holiday_name((now() AT TIME ZONE 'America/Sao_Paulo')::date) AS h")).rows[0];
  today = now.d;
  holiday = now.h;

  // Grupo A (alerta). Filial 1: nas 5 semanas anteriores, no dia da semana de hoje, R$ 30 às 8h,
  // R$ 70 às 10h e R$ 100 às 18h; hoje, R$ 20 logo depois da meia-noite. Filial 2: só 3 semanas de
  // história e nenhuma venda hoje.
  const cashA = await prepare(a);
  const history1 = [];
  for (let week = 1; week <= 5; week += 1) {
    const day = dateOf(7 * week);
    history1.push(sale(a, cashA.cash1, 30, at(day, '08:00:00')), sale(a, cashA.cash1, 70, at(day, '10:00:00')), sale(a, cashA.cash1, 100, at(day, '18:00:00')));
  }
  history1.push(sale(a, cashA.cash1, 20, at(today, '00:00:01')));
  await push(a.terminal1, history1);
  const history2 = [];
  for (let week = 1; week <= 3; week += 1) history2.push(sale(a, cashA.cash2, 100, at(dateOf(7 * week), '10:00:00')));
  await push(a.terminal2, history2);

  // Grupo B (calendário). 120 dias de R$ 100 por dia; no dia 5 de cada mês, R$ 200.
  const cashB = await prepare(b);
  const daily = [];
  for (let n = 120; n >= 1; n -= 1) {
    const day = dateOf(n);
    daily.push(sale(b, cashB.cash1, day.endsWith('-05') ? 200 : 100, at(day, '12:00:00')));
  }
  for (let i = 0; i < daily.length; i += 40) await push(b.terminal1, daily.slice(i, i + 40));
  await refresh();
}, 120_000);
afterAll(closePools);

describe('painel: mesmo dia do mês, calendário da farmácia e alerta de desvio', () => {
  it('mesmo dia do mês: o dia 15 com o dia 15 do mês anterior; dia que não existe fica sem comparação', async () => {
    const d = await dashboard(b.admin, '2026-03-15', '2026-03-16', { compare: 'month_day' });
    expect(d.compare.mode).toBe('month_day');
    expect(d.previous).toEqual({ from: '2026-02-15', to: '2026-02-16' });
    expect(d.daily.map((x) => x.previous_day)).toEqual(['2026-02-15', '2026-02-16']);
    // Fevereiro não tem dia 30 nem 31.
    const end = await dashboard(b.admin, '2026-03-28', '2026-03-31', { compare: 'month_day' });
    expect(end.daily.map((x) => x.previous_day)).toEqual(['2026-02-28', null, null, null]);
    await expect(dashboard(b.admin, today, today, { compare: 'dia' })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('calendário: o dia 5, que vende o dobro, aparece como forte; os outros, comuns', async () => {
    const c = await calendar(b.admin);
    expect(c.to).toBe(dateOf(1));
    expect(c.days).toHaveLength(31);
    const five = c.days.find((x) => x.day === 5);
    expect(five).toEqual(expect.objectContaining({ index: 2, status: 'strong' }));
    expect(five.samples).toBeGreaterThanOrEqual(3);
    expect(c.days.find((x) => x.day === 12)).toEqual(expect.objectContaining({ index: 1, status: 'normal' }));
    expect(c.days.filter((x) => x.status === 'strong').map((x) => x.day)).toEqual([5]);
    expect(c.days.filter((x) => x.status === 'weak')).toEqual([]);
    // O próximo dia 5, de hoje em diante.
    expect(c.next_strong).toEqual(expect.objectContaining({ day: 5, index: 2 }));
    expect(c.next_strong.date >= today).toBe(true);
    expect(c.next_strong.date.endsWith('-05')).toBe(true);
    // Por dia útil (dia com venda, numerado no mês): o quinto também.
    expect(c.business_days.find((x) => x.number === 5)).toEqual(expect.objectContaining({ index: 2, status: 'strong' }));
  });

  it('calendário: filtros, permissão e isolamento', async () => {
    // A filial 2 não vendeu nada: nenhum dia tem índice.
    const empty = await calendar(b.admin, { branch: b.branch2.id });
    expect(empty.days.every((x) => x.index === null && x.status === null && x.samples === 0)).toBe(true);
    expect(empty.next_strong).toBeNull();
    expect(empty.business_days).toEqual([]);
    // O grupo A não vê o dia forte do grupo B.
    expect((await calendar(a.admin)).days.filter((x) => x.status === 'strong')).toEqual([]);
    await expect(calendar(b.admin, { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(calendar(b.admin, { branch: a.branch1.id })).rejects.toSatisfy(hasCode('FA002'));
  });

  it('alerta: filial 20% ou mais abaixo do normal para o horário ganha um alerta por dia e avisa quem vê as vendas', async () => {
    // O administrador tem um aparelho com aviso ligado.
    const tokenHash = createHash('sha256').update(randomBytes(16)).digest('hex');
    await ownerPool.query('INSERT INTO user_session (user_id, token_hash, long_lived, last_seen_at) VALUES ($1, $2, true, now())', [a.admin.id, tokenHash]);
    await asUser(a.admin, (c) => c.query('SELECT app.register_push_device($1, $2)', [tokenHash, `token-de-aviso-do-teste-${tag()}`]));
    await ownerPool.query(`UPDATE push_notification SET status = 'skipped', finished_at = now() WHERE status = 'pending' AND kind = 'sales_alert'`);

    // Primeira hora do dia: nada. Às 9h o normal até ali (R$ 30) é menos de um quarto do dia: cedo demais.
    await scan('00:30:00');
    await scan('09:10:00');
    expect(await alertsOf(a.branch1)).toEqual([]);

    await scan('15:20:00');
    if (holiday) {
      // Feriado nacional não gera alerta.
      expect(await alertsOf(a.branch1)).toEqual([]);
      return;
    }
    const alerts = await alertsOf(a.branch1);
    expect(alerts).toHaveLength(1);
    expect(alerts[0]).toEqual(expect.objectContaining({ hour: 15, so_far: '20.00', expected: '100.00' }));
    // Menos de 4 dias iguais com venda: a filial 2 fica de fora.
    expect(await alertsOf(a.branch2)).toEqual([]);
    // Um por filial por dia.
    await scan('16:20:00');
    expect(await alertsOf(a.branch1)).toHaveLength(1);

    const notices = (await ownerPool.query("SELECT * FROM push_notification WHERE kind = 'sales_alert' AND reference_id = $1", [alerts[0].id])).rows;
    expect(notices.map((n) => n.user_id)).toEqual([a.admin.id]);
    const wanted = () => ownerPool.query('SELECT app.push_still_wanted(n) AS w FROM push_notification n WHERE n.id = $1', [notices[0].id]).then((r) => r.rows[0].w);
    expect(await wanted()).toBe(true);

    const mine = await myAlerts(a.admin);
    expect(mine.today).toBe(today);
    expect(mine.alerts).toEqual([{
      id: alerts[0].id, branch_id: a.branch1.id, branch: a.branch1.name, day: today, hour: 15, so_far: 20, expected: 100, pct: -80,
      // O clima do dia só chega na madrugada seguinte.
      rain_mm: null, temp_max: null,
    }]);
    // O outro grupo só vê o dele: a filial que vende todo dia e hoje não vendeu nada.
    expect((await myAlerts(b.admin)).alerts).toEqual([
      expect.objectContaining({ branch_id: b.branch1.id, so_far: 0, expected: 100, pct: -100 }),
    ]);

    // Alerta desfeito: o aviso não sai mais.
    await ownerPool.query('UPDATE sales_alert SET deleted_at = now() WHERE id = $1', [alerts[0].id]);
    expect(await wanted()).toBe(false);
    expect((await myAlerts(a.admin)).alerts).toEqual([]);
  });

  it('alerta: a verificação é só da rotina do painel', async () => {
    await expect(asUser(a.admin, (c) => c.query('SELECT app.check_sales_alerts()'))).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, (c) => c.query("SELECT app.sales_alerts_scan('2026-01-05 15:00')"))).rejects.toThrow(/permission denied/);
    const n = (await asWorker((c) => c.query('SELECT app.check_sales_alerts() AS n'))).rows[0].n;
    expect(n).toBeGreaterThanOrEqual(0);
  });
});
