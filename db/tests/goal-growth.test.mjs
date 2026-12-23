import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Cadastro de metas: base, crescimento por indicador, metas automáticas da filial e do vendedor, meta
// alterada ou tirada à mão. As datas são fixas no passado (base fevereiro, 28 dias; meta março, 31),
// para a conta não depender do dia nem da hora em que o teste roda.

let a;
let b;
let seller;
let clerk;
let manager;
let session;
let one;
let two;
const MARCH = '2025-03-01';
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
const value = (sql, params) => async (c) => (await c.query(sql, params)).rows[0]?.x;
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), value(sql, params));
const asWorker = (worker, sql, params = []) =>
  committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), value(sql, params));

let sequence = 0;
let saleNumber = 0;
async function push(kind, payload) {
  sequence += 1;
  const { results } = await committed((c) => setTerminal(c, a.terminal1.id),
    value('SELECT app.pdv_push($1::jsonb) AS x', [JSON.stringify([{ id: uuidV7(), sequence, kind, payload }])]));
  expect(results[0]).toEqual(expect.objectContaining({ status: 'applied' }));
}
/** Venda em dinheiro ao meio-dia de [day]; lines: [produto, quantidade, preço, desconto]. */
function sell(day, who, lines) {
  saleNumber += 1;
  const items = lines.map(([product, quantity, price, discount = 0], i) => ({
    id: uuidV7(), line: i + 1, product_id: product, quantity, unit_price: price, discount, total: quantity * price - discount }));
  const total = items.reduce((sum, i) => sum + i.total, 0);
  const discount = items.reduce((sum, i) => sum + i.discount, 0);
  return push('sale', {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: clerk.id, seller_id: who.id, customer_id: null,
    sold_at: new Date(`${day}T12:00:00-03:00`).toISOString(), fiscal_model: '65', items,
    payments: [{ id: uuidV7(), method: 'cash', amount: total, change: 0 }], subtotal: total + discount, discount_total: discount, total,
  });
}
const sheet = (user = a.admin, month = MARCH, branch = null) => asUser(user, 'SELECT app.goal_sheet($1::date, $2) AS x', [month, branch]);
const growth = (data, user = a.admin) => asUser(user, 'SELECT app.save_goal_growth($1::jsonb) AS x', [JSON.stringify(data)]);
const save = (rows, user = a.admin, month = MARCH) => asUser(user, 'SELECT app.save_goals($1::date, $2::jsonb) AS x', [month, JSON.stringify(rows)]);
const rowOf = (data, branch, who = null) => data.rows.find((r) => r.branch_id === branch.id && r.seller_id === (who?.id ?? null));
const runDay = (day) => asWorker('goals', 'SELECT app.goal_run_due($1::timestamptz) AS x', [`${day}T04:00:00-03:00`]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), a.branch1.id]);
    return user;
  };
  seller = await person('Balconista crescimento', 'BALCONISTA');
  clerk = await person('Operador crescimento', 'OPERADOR DE CAIXA');
  // Lança metas só na filial 1, sem ver o custo.
  const roleName = `METAS ${tag().toUpperCase()}`;
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, roleName])).rows[0].id;
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'goals.manage'", [role]);
  manager = await person('Metas da filial', roleName);
  const product = async () => asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS x', [JSON.stringify({ displayName: `Produto meta ${tag()}`, barcode: gtin() })]);
  one = await product();
  two = await product();
  for (const id of [one, two]) await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL) AS x', [id]);
  session = uuidV7();
  await push('cash_session_open', { id: session, operator_id: clerk.id, opened_at: '2024-12-01T11:00:00Z', opening_float: 0 });

  // Fevereiro: 4 vendas, R$ 280, 7 unidades, uma com um item só. Do balconista: 3 vendas, R$ 180.
  await sell('2025-02-03', seller, [[one, 1, 60]]);
  await sell('2025-02-10', seller, [[one, 1, 30], [two, 1, 30]]);
  await sell('2025-02-28', seller, [[one, 1, 40, 10], [two, 1, 30]]);
  await sell('2025-02-14', clerk, [[one, 1, 50], [two, 1, 50]]);
  // Janeiro: R$ 310 em uma venda de um item (31 dias). Março do ano anterior e dezembro: nada.
  await sell('2025-01-15', clerk, [[one, 1, 310]]);
  await asWorker('dashboard', 'SELECT app.refresh_dashboard() AS x');
});
afterAll(closePools);

describe('metas pelo crescimento padrão', () => {
  it('sem percentual não gera meta, mas a tela já mostra a base', async () => {
    expect((await runDay('2025-03-01')).changed).toEqual(expect.any(Number));
    const data = await sheet();
    expect(data).toMatchObject({ month: MARCH, base: 'previous_month', base_from: '2025-02-01', base_to: '2025-02-28', base_closed: true, can_generate: false, can_network: true });
    const goals = rowOf(data, a.branch1).goals;
    // Faturamento e vendas proporcionais aos dias: 280 × 31 / 28 e 4 × 31 / 28.
    expect(goals.revenue).toMatchObject({ base: 310, percent: null, suggested: null, amount: null, automatic: false, removed: false });
    expect(goals.sales.base).toBe(4.43);
    expect(goals.avg_ticket.base).toBe(70);
    expect(goals.items_per_sale.base).toBe(1.75);
    expect(goals.single_item_pct.base).toBe(25);
    expect(goals.discount_pct.base).toBe(3.45);
    expect(rowOf(data, a.branch1, seller).goals.revenue.base).toBe(199.29);
    // Filial sem venda aparece vazia.
    expect(rowOf(data, a.branch2).goals).toEqual({});
  });

  it('percentual da rede, com o próprio da filial por cima; a rotina grava filial e vendedor', async () => {
    await growth({ base: 'previous_month', network: { revenue: 10, sales: 5, avg_ticket: 5, items_per_sale: 5, single_item_pct: -10 } });
    await growth({ branches: { [a.branch1.id]: { avg_ticket: 20 } } }, manager);
    await runDay('2025-03-01');
    const data = await sheet();
    expect(data.growth.network).toEqual({ revenue: 10, sales: 5, avg_ticket: 5, items_per_sale: 5, single_item_pct: -10 });
    expect(data.growth.branches[a.branch1.id]).toEqual({ avg_ticket: 20 });
    const goals = rowOf(data, a.branch1).goals;
    expect(goals.revenue).toMatchObject({ amount: 341, suggested: 341, automatic: true });
    expect(goals.sales).toMatchObject({ amount: 5, automatic: true });
    expect(goals.avg_ticket).toMatchObject({ percent: 20, amount: 84 });
    expect(goals.items_per_sale.amount).toBe(1.84);
    expect(goals.single_item_pct.amount).toBe(22.5);
    // Sem percentual de desconto, não há meta de desconto.
    expect(goals.discount_pct).toMatchObject({ amount: null, suggested: null });
    expect(rowOf(data, a.branch1, seller).goals.revenue).toMatchObject({ amount: 219.21, automatic: true });
    // Faturamento e número de vendas ficam onde o Painel, Metas e a Escala já leem.
    expect((await ownerPool.query('SELECT amount::float8 AS x FROM sales_goal WHERE branch_id = $1 AND month = $2 AND seller_id IS NULL AND deleted_at IS NULL', [a.branch1.id, MARCH])).rows).toEqual([{ x: 341 }]);
    expect((await ownerPool.query("SELECT amount::float8 AS x FROM sales_target WHERE branch_id = $1 AND month = $2 AND seller_id IS NULL AND kind = 'coupons' AND deleted_at IS NULL", [a.branch1.id, MARCH])).rows).toEqual([{ x: 5 }]);
  });

  it('até o dia 3 refaz as automáticas; depois só cria o que falta; repetir não muda nada', async () => {
    const amount = async () => rowOf(await sheet(), a.branch1).goals.revenue.amount;
    await runDay('2025-03-02');
    expect(await amount()).toBe(341);
    await growth({ network: { revenue: 20 } });
    await runDay('2025-03-04');
    expect(await amount()).toBe(341);
    await runDay('2025-03-03');
    expect(await amount()).toBe(372);
    await growth({ network: { discount_pct: -10 } });
    await runDay('2025-03-20');
    expect(rowOf(await sheet(), a.branch1).goals.discount_pct).toMatchObject({ amount: 3.1, automatic: true });
  });

  it('meta alterada à mão, nesta tela ou no Painel, e meta tirada não são mexidas; dá para voltar à automática', async () => {
    const branch_id = a.branch1.id;
    await save([
      { branch_id, seller_id: null, indicator: 'avg_ticket', amount: 99.9 },
      { branch_id, seller_id: null, indicator: 'items_per_sale', amount: null },
      // Mesmo valor da calculada, mas confirmado à mão.
      { branch_id, seller_id: null, indicator: 'single_item_pct', amount: 22.5 },
    ]);
    await asUser(a.admin, 'SELECT app.set_sales_goal($1, $2::date, NULL, 5000) AS x', [branch_id, MARCH]);
    await growth({ network: { single_item_pct: -20 } });
    await runDay('2025-03-01');
    let goals = rowOf(await sheet(), a.branch1).goals;
    expect(goals.avg_ticket).toMatchObject({ amount: 99.9, suggested: 84, automatic: false });
    expect(goals.items_per_sale).toMatchObject({ amount: null, removed: true });
    expect(goals.single_item_pct).toMatchObject({ amount: 22.5, suggested: 20, automatic: false });
    expect(goals.revenue).toMatchObject({ amount: 5000, automatic: false });

    await save(['avg_ticket', 'items_per_sale', 'revenue'].map((indicator) => ({ branch_id, seller_id: null, indicator, automatic: true })));
    goals = rowOf(await sheet(), a.branch1).goals;
    expect(goals.avg_ticket).toMatchObject({ amount: 84, automatic: true });
    expect(goals.items_per_sale).toMatchObject({ amount: 1.84, automatic: true, removed: false });
    expect(goals.revenue).toMatchObject({ amount: 372, automatic: true });
  });

  it('média dos 3 meses conta só os meses com venda; ano passado sem venda fica sem base', async () => {
    await growth({ base: 'average_3_months' });
    const data = await sheet();
    expect(data).toMatchObject({ base_from: '2024-12-01', base_to: '2025-02-28' });
    // Janeiro e fevereiro: R$ 590 em 59 dias, 5 vendas, 2 de um item.
    expect(rowOf(data, a.branch1).goals).toMatchObject({ revenue: { base: 310 }, avg_ticket: { base: 118 }, single_item_pct: { base: 40 } });
    await growth({ base: 'last_year' });
    const year = await sheet();
    expect(year).toMatchObject({ base_from: '2024-03-01', base_to: '2024-03-31' });
    expect(rowOf(year, a.branch1).goals.revenue).toMatchObject({ base: null, suggested: null, amount: 372 });
    await expect(save([{ branch_id: a.branch1.id, seller_id: null, indicator: 'revenue', automatic: true }])).rejects.toSatisfy(hasCode('FA661'));
    await growth({ base: 'previous_month' });
  });

  it('gerar agora: não vale para mês passado nem com a base aberta', async () => {
    const generate = (month, user = a.admin) => asUser(user, 'SELECT app.generate_goals($1::date, NULL) AS x', [month]);
    await expect(generate(MARCH)).rejects.toSatisfy(hasCode('FA661'));
    const day = (await ownerPool.query("SELECT (date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo') + interval '1 month')::date::text AS d")).rows[0].d;
    await expect(generate(day)).rejects.toSatisfy(hasCode('FA394'));
    expect(await sheet(a.admin, day)).toMatchObject({ base_closed: false, can_generate: false });
    const current = (await ownerPool.query("SELECT date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
    expect(await generate(current)).toBe(0);
    await expect(generate(current, seller)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('painel: realizado, meta e situação dos sete indicadores, com a mesma conta da base', async () => {
    const FEBRUARY = '2025-02-01';
    const panel = (filters = {}, user = a.admin, month = FEBRUARY) =>
      asUser(user, 'SELECT app.dashboard_goal_indicators($1::date, $2::jsonb) AS x', [month, JSON.stringify(filters)]);
    const at = (branch, who, indicator, amount) => ({ branch_id: branch.id, seller_id: who?.id ?? null, indicator, amount });
    await save([
      at(a.branch1, null, 'revenue', 280), at(a.branch1, null, 'sales', 5), at(a.branch1, null, 'avg_ticket', 72),
      // Menor é melhor: 25% com meta de 24% está perto; desconto de 3,45% com meta de 3% está fora.
      at(a.branch1, null, 'single_item_pct', 24), at(a.branch1, null, 'discount_pct', 3), at(a.branch1, seller, 'revenue', 100),
    ], a.admin, FEBRUARY);
    const data = await panel();
    expect(data).toMatchObject({ month: FEBRUARY, days: 28, elapsed: 28 });
    const branch = rowOf(data, a.branch1).indicators;
    expect(branch.revenue).toEqual({ goal: 280, achieved: 280, pct: 100, projection: 280, status: 'met' });
    expect(branch.sales).toEqual({ goal: 5, achieved: 4, pct: 80, projection: 4, status: 'below' });
    expect(branch.avg_ticket).toEqual({ goal: 72, achieved: 70, pct: null, projection: null, status: 'near' });
    expect(branch.items_per_sale).toEqual({ goal: null, achieved: 1.75, pct: null, projection: null, status: null });
    expect(branch.single_item_pct).toMatchObject({ achieved: 25, status: 'near' });
    expect(branch.discount_pct).toMatchObject({ achieved: 3.45, status: 'below' });
    // O realizado de fevereiro é a base de março (faturamento e vendas, a menos dos dias do mês).
    const base = rowOf(await sheet(), a.branch1).goals;
    for (const id of ['avg_ticket', 'items_per_sale', 'single_item_pct', 'discount_pct']) expect(branch[id].achieved).toBe(base[id].base);
    expect(rowOf(data, a.branch1, seller).indicators.revenue).toEqual({ goal: 100, achieved: 180, pct: 180, projection: 180, status: 'met' });
    // Vendeu sem meta aparece; filial sem venda também, sem médias.
    expect(rowOf(data, a.branch1, clerk).indicators.revenue).toMatchObject({ goal: null, achieved: 100, status: null });
    expect(rowOf(data, a.branch2).indicators).toMatchObject({ revenue: { achieved: 0, status: null }, avg_ticket: { achieved: null } });

    // Com vendedor, só as linhas dele; com filial, só ela.
    expect((await panel({ seller: seller.id })).rows.map((r) => r.seller_id)).toEqual([seller.id]);
    expect(new Set((await panel({ branch: a.branch1.id })).rows.map((r) => r.branch_id))).toEqual(new Set([a.branch1.id]));

    // Mês que não começou: sem projeção nem situação. Mês atual sem venda: abaixo.
    const month = async (shift) => (await ownerPool.query("SELECT (date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo') + $1::interval)::date::text AS d", [shift])).rows[0].d;
    const [now, next] = [await month('0 month'), await month('1 month')];
    for (const m of [now, next]) await save([at(a.branch1, null, 'sales', 10)], a.admin, m);
    expect(rowOf(await panel({}, a.admin, next), a.branch1).indicators.sales).toEqual({ goal: 10, achieved: 0, pct: 0, projection: null, status: null });
    expect(rowOf(await panel({}, a.admin, now), a.branch1).indicators.sales).toMatchObject({ goal: 10, achieved: 0, projection: 0, status: 'below' });

    // Margem só para quem vê o custo; sem permissão e outro grupo não veem.
    expect(branch).toHaveProperty('margin_pct');
    expect(rowOf(await panel({}, manager), a.branch1).indicators).not.toHaveProperty('margin_pct');
    await expect(panel({}, seller)).rejects.toSatisfy(hasCode('FA002'));
    expect((await panel({}, b.admin)).rows.some((r) => r.branch_id === a.branch1.id)).toBe(false);
    await expect(panel({ branch: a.branch1.id }, b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(panel({ seller: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(panel({}, a.admin, null)).rejects.toSatisfy(hasCode('FA620'));
  });

  it('permissões: rede só com todas as filiais, margem só com o custo, outro grupo não vê nem grava', async () => {
    await expect(growth({ network: { revenue: 1 } }, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(growth({ base: 'last_year' }, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(growth({ branches: { [a.branch2.id]: { revenue: 1 } } }, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(sheet(seller)).rejects.toSatisfy(hasCode('FA002'));
    const mine = await sheet(manager);
    expect(mine.can_network).toBe(false);
    expect(mine.branches.map((x) => x.branch_id)).toEqual([a.branch1.id]);
    const margin = { branch_id: a.branch1.id, seller_id: null, indicator: 'margin_pct', amount: 35 };
    await expect(save([margin], manager)).rejects.toSatisfy(hasCode('FA002'));
    await save([margin]);
    expect(rowOf(await sheet(), a.branch1).goals.margin_pct).toMatchObject({ amount: 35, automatic: false });
    expect(rowOf(await sheet(manager), a.branch1).goals).not.toHaveProperty('margin_pct');
    await expect(save([margin], b.admin)).rejects.toSatisfy(hasCode('FA002'));
    expect((await sheet(b.admin)).rows.some((r) => r.branch_id === a.branch1.id)).toBe(false);
    await expect(asUser(a.admin, 'SELECT app.goal_run_due(now()) AS x')).rejects.toSatisfy(hasCode('FA002'));
  });

  it('valores inválidos são recusados e nada é gravado', async () => {
    const at = { branch_id: a.branch1.id, seller_id: null };
    for (const bad of [{ indicator: 'sales', amount: 1.5 }, { indicator: 'revenue', amount: 0 }, { indicator: 'revenue', amount: -1 },
      { indicator: 'avg_ticket', amount: 1.234 }, { indicator: 'single_item_pct', amount: 100.01 }, { indicator: 'nada', amount: 1 }]) {
      await expect(save([{ ...at, indicator: 'avg_ticket', amount: 77 }, { ...at, ...bad }])).rejects.toSatisfy(hasCode('FA661'));
    }
    await expect(save([])).rejects.toSatisfy(hasCode('FA005'));
    await expect(save([{ ...at, indicator: 'revenue', amount: 'x' }])).rejects.toSatisfy(hasCode('FA005'));
    await expect(save([{ ...at, seller_id: b.admin.id, indicator: 'revenue', amount: 1 }])).rejects.toSatisfy(hasCode('FA006'));
    for (const bad of [{ network: { revenue: -100 } }, { network: { revenue: 501 } }, { network: { revenue: 1.234 } }, { network: { nada: 1 } }, { network: { revenue: '1' } }, { base: 'x' }]) {
      await expect(growth(bad)).rejects.toSatisfy(hasCode('FA396'));
    }
    await expect(growth({ branches: { x: { revenue: 1 } } })).rejects.toSatisfy(hasCode('FA005'));
    await expect(growth({ network: [] })).rejects.toSatisfy(hasCode('FA005'));
    expect(rowOf(await sheet(), a.branch1).goals.avg_ticket.amount).toBe(84);
    // Percentual nulo na filial volta ao da rede.
    await growth({ branches: { [a.branch1.id]: { avg_ticket: null } } });
    expect(rowOf(await sheet(), a.branch1).goals.avg_ticket).toMatchObject({ percent: 5, suggested: 73.5 });
  });
});
