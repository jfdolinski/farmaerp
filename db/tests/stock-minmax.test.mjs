import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Calculadora de estoque, fase 3: estoque mínimo e máximo pelos dias de cobertura da subcategoria em cada curva.

let a;
let b;
let session;
let clockMs = Date.now();
let sequence = 0;
let saleNumber = 700000 + randomInt(9000);
let today;
const DAY = 86400000;

const tag = () => randomBytes(4).toString('hex');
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
async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
async function push(entries) {
  const rows = await run((c) => setTerminal(c, a.terminal1.id), 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence, kind, payload };
  }))]);
  return rows[0].r.results;
}
const newProduct = async (name) => {
  const id = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [id]);
  return id;
};
/** Meio-dia (horário de Brasília) de `days` dias atrás. */
const daysAgo = (days) => new Date(Date.parse(`${today}T15:00:00Z`) - days * DAY);
const dayOf = (days) => daysAgo(days).toISOString().slice(0, 10);
async function sell(product, quantity, days) {
  saleNumber += 1;
  const id = uuidV7();
  const item = uuidV7();
  const total = quantity * 10;
  const results = await push([['sale', {
    id, number: saleNumber, cash_session_id: session, operator_id: a.admin.id, customer_id: null, seller_id: null, quote_id: null,
    sold_at: daysAgo(days).toISOString(), fiscal_model: '65',
    items: [{ id: item, line: 1, product_id: product, quantity, unit_price: 10, discount: 0, total }],
    payments: [{ id: uuidV7(), method: 'cash', amount: total }], subtotal: total, discount_total: 0, total,
  }]]);
  if (results[0].status !== 'applied') throw new Error(JSON.stringify(results[0]));
  return { id, item, number: saleNumber };
}
const receive = (product, quantity, days) => ownerPool.query(
  "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at) VALUES ($1, $2, $3, 'adjustment', $4, 'teste do mínimo e máximo', $5)",
  [a.group.id, a.branch1.id, product, quantity, daysAgo(days)]);
const OPEN = { sunday: 'full', monday: 'full', tuesday: 'full', wednesday: 'full', thursday: 'full', friday: 'full', saturday: 'full', holiday: 'full' };
const DAYS = { aMin: 5, aMax: 10, bMin: 8, bMax: 15, cMin: 10, cMax: 20, dMin: 18, dMax: 35 };
let BASE;
const simulate = async (data = BASE, search = null, status = null, user = a.admin, branch = a.branch1.id) =>
  (await asUser(user, 'SELECT app.stock_minmax_simulate($1, $2::jsonb, $3, $4) AS r', [branch, JSON.stringify(data), search, status]))[0].r;
const row = (result, product) => result.products.find((item) => item.id === product);
const setRule = (branch, category, days, user = a.admin) =>
  asUser(user, 'SELECT app.set_stock_coverage_rule($1, $2, $3::jsonb)', [branch, category, days === null ? null : JSON.stringify(days)]);
const rules = async (user = a.admin, branch = a.branch1.id) => (await asUser(user, 'SELECT app.stock_coverage_rules($1) AS r', [branch]))[0].r;
const newCategory = async (parent, level, name, group = a.group.id) => (await ownerPool.query(
  'INSERT INTO product_category (economic_group_id, parent_id, level, name) VALUES ($1, $2, $3, $4) RETURNING id', [group, parent, level, `${name} ${tag()}`])).rows[0].id;
/** Sem os dias padrão, que a subcategoria nova recebe sozinha: os testes escolhem quando ela tem dias. */
const category = async (...args) => {
  const id = await newCategory(...args);
  await ownerPool.query('UPDATE stock_coverage_rule SET deleted_at = now() WHERE category_id = $1', [id]);
  return id;
};
const place = (product, sub) => ownerPool.query('UPDATE product SET category_id = $2 WHERE id = $1', [product, sub]);
const curve = (product, letter) => ownerPool.query(
  'INSERT INTO product_abc (economic_group_id, branch_id, product_id, curve, quantity, working_days, monthly_average, calculated_at) VALUES ($1, $2, $3, $4, 1, 30, 1, now())',
  [a.group.id, a.branch1.id, product, letter]);

let manager;
let department;
let middle;
let subMain;
let subEmpty;
let subOther;
let pA;
let pD;
let pSlow;
let pNoCurve;
let pNoDays;
let pNoCategory;
let pBig;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT app.local_today()::text AS d")).rows[0].d;
  BASE = { periodDays: 30, endOn: dayOf(1), calendar: OPEN };
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Gerente ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2), ($1, $3)', [manager.id, a.branch1.id, a.branch2.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: a.admin.id, opened_at: daysAgo(60).toISOString(), opening_float: 0 }]]);
  department = await category(null, 1, 'Departamento');
  middle = await category(department, 2, 'Categoria');
  subMain = await category(middle, 3, 'Com dias');
  subEmpty = await category(middle, 3, 'Sem dias');
  subOther = await category(middle, 3, 'Outra');
  [pA, pD, pSlow, pNoCurve, pNoDays, pNoCategory, pBig] = await Promise.all(
    ['Curva A', 'Curva D', 'Vende pouco', 'Sem curva', 'Sem dias', 'Sem subcategoria', 'Negociado'].map((name) => newProduct(name)));
  for (const product of [pA, pD, pSlow, pNoCurve, pBig]) await place(product, subMain);
  await place(pNoDays, subEmpty);
  for (const [product, letter] of [[pA, 'A'], [pD, 'D'], [pSlow, 'C'], [pNoDays, 'B'], [pNoCategory, 'A'], [pBig, 'A']]) await curve(product, letter);
  // Curva A: 90 no período de 30 dias (3 por dia), em vendas de 9.
  for (let index = 0; index < 10; index += 1) await sell(pA, 9, 2 + index * 2);
  // Curva D: 7 no período.
  for (let index = 0; index < 7; index += 1) await sell(pD, 1, 3 + index * 3);
  // Vende 1 no período.
  await sell(pSlow, 1, 5);
  await sell(pNoCurve, 4, 5);
  await sell(pNoDays, 6, 5);
  await sell(pNoCategory, 6, 5);
  // Vende de 2 a 5 e teve uma venda de 10.000: a média limpa é 35.
  for (const [index, quantity] of [2, 3, 4, 5, 2, 3, 4, 5, 3, 4].entries()) await sell(pBig, quantity, 2 + index * 2);
  await sell(pBig, 10000, 12);
  // Estoque de agora: A com 12 (abaixo), D com 20 (acima), o negociado com 10 (dentro).
  await receive(pA, 12 + 90, 40);
  await receive(pD, 20 + 7, 40);
  await receive(pBig, 10 + 10035, 40);
});
afterAll(closePools);

describe('dias de cobertura', () => {
  it('grava os dias da rede e a exceção da filial; lista as subcategorias com os dois', async () => {
    await setRule(null, subMain, DAYS);
    let list = await rules();
    expect(list).toMatchObject({ canManageGroup: true, canManageBranch: true });
    const main = list.rules.find((item) => item.categoryId === subMain);
    expect(main.path).toMatch(/^DEPARTAMENTO .* › CATEGORIA .* › COM DIAS /);
    expect(main).toMatchObject({ group: DAYS, branch: null });
    expect(list.rules.find((item) => item.categoryId === subEmpty)).toMatchObject({ group: null, branch: null });
    // Exceção da filial e troca dos dias (o mesmo registro muda; nada é apagado).
    const own = { ...DAYS, aMin: 7, aMax: 14 };
    await setRule(a.branch1.id, subMain, own);
    await setRule(a.branch1.id, subMain, { ...own, aMax: 20 });
    list = await rules();
    expect(list.rules.find((item) => item.categoryId === subMain)).toMatchObject({ group: DAYS, branch: { ...own, aMax: 20 } });
    expect((await rules(a.admin, a.branch2.id)).rules.find((item) => item.categoryId === subMain)).toMatchObject({ group: DAYS, branch: null });
    // Tirar a exceção é exclusão lógica.
    await setRule(a.branch1.id, subMain, null);
    expect((await rules()).rules.find((item) => item.categoryId === subMain).branch).toBeNull();
    const stored = (await ownerPool.query('SELECT branch_id, deleted_at FROM stock_coverage_rule WHERE category_id = $1 ORDER BY created_at, id OFFSET 1', [subMain])).rows;
    expect(stored).toHaveLength(2);
    expect(stored[0]).toMatchObject({ branch_id: null, deleted_at: null });
    expect(stored[1].deleted_at).not.toBeNull();
  });

  it('recusa dias inválidos com FA254', async () => {
    const bad = [
      { ...DAYS, aMin: 0 }, { ...DAYS, dMax: 366 }, { ...DAYS, bMin: 16 }, { ...DAYS, cMin: 1.5 }, { ...DAYS, aMax: '10' },
      { aMin: 5, aMax: 10 }, [],
    ];
    for (const days of bad) await expect(setRule(null, subMain, days)).rejects.toSatisfy(hasCode('FA254'));
    // Só subcategoria (nível 3) do próprio grupo.
    await expect(setRule(null, middle, DAYS)).rejects.toSatisfy(hasCode('FA254'));
    const foreign = await category(await category(await category(null, 1, 'D', b.group.id), 2, 'C', b.group.id), 3, 'S', b.group.id);
    await expect(setRule(null, foreign, DAYS)).rejects.toSatisfy(hasCode('FA254'));
    await expect(simulate(BASE, null, 'outro')).rejects.toSatisfy(hasCode('FA254'));
  });

  it('permissão: a rede é de quem configura todas as filiais; a filial, de quem configura nela', async () => {
    expect(await rules(manager)).toMatchObject({ canManageGroup: false, canManageBranch: true });
    await expect(setRule(null, subMain, DAYS, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setRule(a.branch2.id, subMain, DAYS, manager)).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(manager, 'SELECT app.fill_stock_coverage_rules(NULL)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(setRule(a.branch1.id, subMain, DAYS, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(simulate(BASE, null, null, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setRule(a.branch1.id, subMain, DAYS, b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(rules(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    // O gerente da filial grava e tira a exceção dela.
    await setRule(a.branch1.id, subOther, DAYS, manager);
    await setRule(a.branch1.id, subOther, null, manager);
    // A tabela só mostra os dias do próprio grupo.
    const seen = await asUser(b.admin, 'SELECT count(*)::int AS n FROM v_stock_coverage_rule WHERE category_id = $1', [subMain]);
    expect(seen[0].n).toBe(0);
  });
});

describe('dias padrão da rede', () => {
  const standard = async (user = a.admin) => (await rules(user)).standard;
  const setStandard = (days, user = a.admin) => asUser(user, 'SELECT app.set_stock_coverage_default($1::jsonb)', [JSON.stringify(days)]);
  const groupDays = async (id) => (await rules()).rules.find((item) => item.categoryId === id).group;

  it('subcategoria nova nasce com o padrão; mudar o padrão não mexe nas que já existem; tirar os dias não volta', async () => {
    expect(await standard()).toEqual(DAYS);
    const first = await newCategory(middle, 3, 'Nasce com dias');
    expect(await groupDays(first)).toEqual(DAYS);
    const other = { ...DAYS, aMin: 6, aMax: 11 };
    await setStandard(other);
    expect(await standard()).toEqual(other);
    expect(await groupDays(first)).toEqual(DAYS);
    const second = await newCategory(middle, 3, 'Com o padrão novo');
    expect(await groupDays(second)).toEqual(other);
    await setRule(null, second, null);
    await ownerPool.query("UPDATE product_category SET name = name || ' X' WHERE id = $1", [second]);
    expect(await groupDays(second)).toBeNull();
    // "Preencher as vazias" sem dias informados usa o padrão gravado; desfeito para os outros testes.
    await setRule(null, second, other);
    // Departamento e categoria não têm dias.
    const top = await newCategory(null, 1, 'Só departamento');
    const mid = await newCategory(top, 2, 'Só categoria');
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM stock_coverage_rule WHERE category_id = ANY ($1)', [[top, mid]])).rows[0].n).toBe(0);
    // Gravar de novo muda o mesmo registro.
    await setStandard(DAYS);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM stock_coverage_default WHERE economic_group_id = $1', [a.group.id])).rows[0].n).toBe(1);
  });

  it('só quem configura a rede muda o padrão, com dias válidos; o do outro cliente não aparece', async () => {
    for (const user of [manager, a.oneBranchUser]) await expect(setStandard(DAYS, user)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setStandard({ ...DAYS, aMin: 11 })).rejects.toSatisfy(hasCode('FA254'));
    expect((await asUser(b.admin, 'SELECT count(*)::int AS n FROM v_stock_coverage_default'))[0].n).toBe(0);
  });
});

describe('mínimo e máximo', () => {
  it('média limpa por dia × dias da curva, arredondando para cima', async () => {
    const result = await simulate();
    expect(result).toMatchObject({ periodDays: 30, workingDays: 30 });
    // A: 90 ÷ 30 = 3 por dia; 3 × 5 = 15 e 3 × 10 = 30. Estoque 12: abaixo do mínimo.
    expect(row(result, pA)).toMatchObject({ curve: 'A', average: 90, daysSource: 'group', minDays: 5, maxDays: 10, minimum: 15, maximum: 30, stock: 12, status: 'below' });
    expect(row(result, pA).path).toMatch(/› COM DIAS /);
    // D: 7 ÷ 30 × 18 = 4,2 → 5; 7 ÷ 30 × 35 = 8,17 → 9. Estoque 20: acima do máximo.
    expect(row(result, pD)).toMatchObject({ curve: 'D', average: 7, minDays: 18, maxDays: 35, minimum: 5, maximum: 9, stock: 20, status: 'above' });
    // Vende 1 no mês: 1 ÷ 30 × 10 = 0,33 → 1; × 20 = 0,67 → 1. Vendeu sem ter entrada (saldo −1): abaixo.
    expect(row(result, pSlow)).toMatchObject({ curve: 'C', average: 1, minimum: 1, maximum: 1, stock: -1, status: 'below' });
    // A venda de 10.000 não entra: média 35 → 35 ÷ 30 × 5 = 5,83 → 6; × 10 = 11,67 → 12. Estoque 10: dentro.
    expect(row(result, pBig)).toMatchObject({ average: 35, minimum: 6, maximum: 12, stock: 10, status: 'within' });
  });

  it('sem curva ou sem dias cadastrados: não calcula', async () => {
    const result = await simulate();
    expect(row(result, pNoCurve)).toMatchObject({ curve: null, minimum: null, maximum: null, status: 'no_curve' });
    expect(row(result, pNoDays)).toMatchObject({ curve: 'B', minDays: null, minimum: null, maximum: null, daysSource: null, status: 'no_days' });
    expect(row(result, pNoCategory)).toMatchObject({ curve: 'A', path: null, minimum: null, status: 'no_days' });
    expect(result.total).toBe(result.below + result.within + result.above + result.noCurve + result.noDays);
    expect(result).toMatchObject({ below: 2, within: 1, above: 1, noCurve: 1, noDays: 2, total: 7, listed: 7 });
  });

  it('a exceção da filial vence os dias da rede, só nela', async () => {
    await setRule(a.branch1.id, subMain, { ...DAYS, aMin: 3, aMax: 4 });
    const result = await simulate();
    expect(row(result, pA)).toMatchObject({ daysSource: 'branch', minDays: 3, maxDays: 4, minimum: 9, maximum: 12, stock: 12, status: 'within' });
    expect(row(result, pD)).toMatchObject({ daysSource: 'branch', minimum: 5, maximum: 9 });
    await setRule(a.branch1.id, subMain, null);
    expect(row(await simulate(), pA)).toMatchObject({ daysSource: 'group', minimum: 15, maximum: 30 });
  });

  it('filtra pela situação e pela busca', async () => {
    const below = await simulate(BASE, null, 'below');
    expect(below.products.map((item) => item.id).sort()).toEqual([pA, pSlow].sort());
    expect(below).toMatchObject({ listed: 2, total: 7 });
    const found = await simulate(BASE, 'negociado');
    expect(found.products.map((item) => item.id)).toEqual([pBig]);
  });

  it('preenche as subcategorias vazias com o padrão, sem mexer nas que já têm dias', async () => {
    await setRule(null, subMain, { ...DAYS, aMax: 12 });
    const filled = (await asUser(a.admin, 'SELECT app.fill_stock_coverage_rules(NULL) AS n'))[0].n;
    expect(filled).toBe(2);
    const list = await rules();
    expect(list.rules.find((item) => item.categoryId === subEmpty).group).toEqual(DAYS);
    expect(list.rules.find((item) => item.categoryId === subMain).group.aMax).toBe(12);
    expect((await asUser(a.admin, 'SELECT app.fill_stock_coverage_rules(NULL) AS n'))[0].n).toBe(0);
    // Agora o produto da subcategoria que estava vazia tem mínimo e máximo: B, 6 ÷ 30 × 8 = 1,6 → 2; × 15 = 3.
    expect(row(await simulate(), pNoDays)).toMatchObject({ daysSource: 'group', minimum: 2, maximum: 3, status: 'below' });
    // Padrão informado na tela.
    const other = await category(middle, 3, 'Nova');
    const custom = { aMin: 1, aMax: 2, bMin: 3, bMax: 4, cMin: 5, cMax: 6, dMin: 7, dMax: 8 };
    expect((await asUser(a.admin, 'SELECT app.fill_stock_coverage_rules($1::jsonb) AS n', [JSON.stringify(custom)]))[0].n).toBe(1);
    expect((await rules()).rules.find((item) => item.categoryId === other).group).toEqual(custom);
    await expect(asUser(a.admin, 'SELECT app.fill_stock_coverage_rules($1::jsonb)', [JSON.stringify({ ...custom, aMin: 9 })])).rejects.toSatisfy(hasCode('FA254'));
  });
});

describe('gravar o mínimo e o máximo (fase 4)', () => {
  const level = async (product, branch = a.branch1.id) =>
    (await ownerPool.query('SELECT minimum, maximum, locked, calculated_minimum, calculated_maximum, curve, min_days, max_days, average::float8 AS average FROM product_stock_level WHERE branch_id = $1 AND product_id = $2 AND deleted_at IS NULL', [branch, product])).rows[0] ?? null;
  const events = async (product) =>
    (await ownerPool.query('SELECT from_minimum, from_maximum, to_minimum, to_maximum, reason FROM product_stock_level_event WHERE product_id = $1 ORDER BY occurred_at, created_at, id', [product])).rows;
  const settings = async (user = a.admin, branch = a.branch1.id) => (await asUser(user, 'SELECT app.stock_minmax_settings($1) AS r', [branch]))[0].r;
  const preview = async (user = a.admin) => (await asUser(user, 'SELECT app.stock_minmax_preview($1) AS r', [a.branch1.id]))[0].r;
  const save = async (user = a.admin) => (await asUser(user, 'SELECT app.stock_minmax_save($1) AS r', [a.branch1.id]))[0].r;
  const lock = (product, data, user = a.admin, branch = a.branch1.id) =>
    asUser(user, 'SELECT app.set_product_stock_lock($1, $2, $3::jsonb)', [branch, product, data === null ? null : JSON.stringify(data)]);
  const worker = async (at) => {
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await client.query("SELECT set_config('app.worker', 'abc', true)");
      const { rows } = await client.query('SELECT app.product_abc_run_due($1) AS r', [at]);
      await client.query('COMMIT');
      return rows[0].r;
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
  };

  beforeAll(async () => {
    // Parâmetros oficiais iguais aos da simulação: 30 dias, aberto todos os dias; a curva não muda sozinha.
    await asUser(a.admin, 'SELECT app.set_product_abc_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify(
      { periodDays: 30, aMin: 10, bMin: 5, cMin: 2, dMin: 0.01, aIntervalDays: 365, bIntervalDays: 365, cIntervalDays: 365, dIntervalDays: 365 })]);
    await asUser(a.admin, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify(OPEN)]);
    await setRule(null, subMain, DAYS);
  });

  it('antes de gravar: padrões, rotina desligada e a prévia do que muda', async () => {
    expect(await settings()).toMatchObject({ sensitivity: 3, floor: 10, minSales: 5, autoEnabled: false, lastRunAt: null, canManage: true, saved: 0, locked: 0 });
    const before = await preview();
    expect(before).toMatchObject({ periodTo: dayOf(1), periodFrom: dayOf(30), changed: before.new, removed: 0, up: 0, down: 0, locked: 0 });
    expect(before.new).toBe(before.total);
    expect(before.total).toBeGreaterThanOrEqual(4);
    expect(await level(pA)).toBeNull();
  });

  it('grava a mesma conta da simulação, com histórico, e liga a rotina', async () => {
    const simulated = await simulate();
    const result = await save();
    expect(result).toMatchObject({ changed: result.new, removed: 0, up: 0, down: 0 });
    expect(await level(pA)).toMatchObject({ minimum: 15, maximum: 30, locked: false, calculated_minimum: 15, calculated_maximum: 30, curve: 'A', min_days: 5, max_days: 10, average: 90 });
    expect(await level(pD)).toMatchObject({ minimum: 5, maximum: 9 });
    expect(await level(pBig)).toMatchObject({ minimum: 6, maximum: 12 });
    for (const item of simulated.products.filter((product) => product.minimum !== null)) {
      expect(await level(item.id)).toMatchObject({ minimum: item.minimum, maximum: item.maximum });
    }
    // Sem curva: não ganha registro.
    expect(await level(pNoCurve)).toBeNull();
    expect(await events(pA)).toEqual([{ from_minimum: null, from_maximum: null, to_minimum: 15, to_maximum: 30, reason: 'save' }]);
    const after = await settings();
    expect(after).toMatchObject({ autoEnabled: true, saved: result.total, locked: 0 });
    expect(after.lastRunAt).not.toBeNull();
    // A simulação mostra o gravado ao lado; gravar de novo não muda nada nem repete o histórico.
    expect(row(await simulate(), pA)).toMatchObject({ minimum: 15, savedMinimum: 15, savedMaximum: 30, locked: false });
    expect(await preview()).toMatchObject({ changed: 0, new: 0 });
    expect(await save()).toMatchObject({ changed: 0 });
    expect(await events(pA)).toHaveLength(1);
  });

  it('mudou a conta: a prévia conta quem sobe e quem desce e a gravação registra', async () => {
    await setRule(null, subMain, { ...DAYS, aMin: 10, aMax: 20, dMin: 3, dMax: 6 });
    expect(await preview()).toMatchObject({ up: 2, down: 1, new: 0, removed: 0, changed: 3 });
    expect(await save()).toMatchObject({ up: 2, down: 1, changed: 3 });
    expect(await level(pA)).toMatchObject({ minimum: 30, maximum: 60 });
    expect(await level(pD)).toMatchObject({ minimum: 1, maximum: 2 });
    expect((await events(pD)).at(-1)).toEqual({ from_minimum: 5, from_maximum: 9, to_minimum: 1, to_maximum: 2, reason: 'save' });
    // Subcategoria fica sem dias: o produto fica sem mínimo e máximo, mas o registro continua.
    await place(pD, await category(middle, 3, 'Vazia'));
    expect(await preview()).toMatchObject({ removed: 1, changed: 1 });
    await save();
    expect(await level(pD)).toMatchObject({ minimum: null, maximum: null, calculated_minimum: null });
    expect((await events(pD)).at(-1)).toMatchObject({ to_minimum: null, to_maximum: null });
    await place(pD, subMain);
    await setRule(null, subMain, DAYS);
    await save();
    expect(await level(pA)).toMatchObject({ minimum: 15, maximum: 30 });
  });

  it('trava manual: a conta não mexe no travado; destravar volta ao calculado', async () => {
    await lock(pA, { minimum: 40, maximum: 80 });
    expect(await level(pA)).toMatchObject({ minimum: 40, maximum: 80, locked: true, calculated_minimum: 15, calculated_maximum: 30 });
    expect((await events(pA)).at(-1)).toEqual({ from_minimum: 15, from_maximum: 30, to_minimum: 40, to_maximum: 80, reason: 'lock' });
    await setRule(null, subMain, { ...DAYS, aMin: 6, aMax: 12 });
    expect(await preview()).toMatchObject({ locked: 1 });
    const count = (await events(pA)).length;
    await save();
    expect(await level(pA)).toMatchObject({ minimum: 40, maximum: 80, locked: true, calculated_minimum: 18, calculated_maximum: 36 });
    expect(await events(pA)).toHaveLength(count);
    expect(row(await simulate(), pA)).toMatchObject({ minimum: 18, savedMinimum: 40, savedMaximum: 80, locked: true });
    expect(await settings()).toMatchObject({ locked: 1 });
    await lock(pA, null);
    expect(await level(pA)).toMatchObject({ minimum: 18, maximum: 36, locked: false });
    expect((await events(pA)).at(-1)).toEqual({ from_minimum: 40, from_maximum: 80, to_minimum: 18, to_maximum: 36, reason: 'unlock' });
    await lock(pA, null);
    expect(await events(pA)).toHaveLength(count + 1);
    // Produto que nunca teve conta também pode ser travado; destravado, fica sem mínimo e máximo.
    await lock(pNoCurve, { minimum: 0, maximum: 3 });
    expect(await level(pNoCurve)).toMatchObject({ minimum: 0, maximum: 3, locked: true, calculated_minimum: null });
    await save();
    expect(await level(pNoCurve)).toMatchObject({ minimum: 0, maximum: 3, locked: true });
    await lock(pNoCurve, null);
    expect(await level(pNoCurve)).toMatchObject({ minimum: null, maximum: null, locked: false });
    await setRule(null, subMain, DAYS);
    await save();
  });

  it('recusa valores inválidos (FA255, FA253) e quem não pode (FA002)', async () => {
    for (const data of [{ minimum: 5 }, { minimum: 9, maximum: 5 }, { minimum: -1, maximum: 5 }, { minimum: 1.5, maximum: 5 }, { minimum: '1', maximum: 5 }, { minimum: 1, maximum: 10000000 }, []]) {
      await expect(lock(pA, data)).rejects.toSatisfy(hasCode('FA255'));
    }
    const foreign = (await asUser(b.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Outro ${tag()}`, barcode: gtin() })]))[0].id;
    await expect(lock(foreign, { minimum: 1, maximum: 2 })).rejects.toSatisfy(hasCode('FA255'));
    const set = (data, user = a.admin) => asUser(user, 'SELECT app.set_stock_minmax_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify(data)]);
    const GOOD = { sensitivity: 3, floor: 10, minSales: 5, autoEnabled: true };
    for (const data of [{ ...GOOD, sensitivity: 1 }, { ...GOOD, floor: 0 }, { ...GOOD, minSales: 2 }, { ...GOOD, autoEnabled: 'sim' }, { sensitivity: 3, floor: 10, minSales: 5 }]) {
      await expect(set(data)).rejects.toSatisfy(hasCode('FA253'));
    }
    for (const user of [a.oneBranchUser, b.admin]) {
      await expect(save(user)).rejects.toSatisfy(hasCode('FA002'));
      await expect(preview(user)).rejects.toSatisfy(hasCode('FA002'));
      await expect(lock(pA, { minimum: 1, maximum: 2 }, user)).rejects.toSatisfy(hasCode('FA002'));
      await expect(set(GOOD, user)).rejects.toSatisfy(hasCode('FA002'));
    }
    await expect(settings(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    // O gerente da filial grava e trava nela.
    await lock(pSlow, { minimum: 2, maximum: 4 }, manager);
    await lock(pSlow, null, manager);
    expect(await save(manager)).toMatchObject({ changed: 0 });
    const seen = await asUser(b.admin, 'SELECT count(*)::int AS n FROM v_product_stock_level WHERE product_id = $1', [pA]);
    expect(seen[0].n).toBe(0);
  });

  it('o corte gravado entra na conta: com piso menor, mais vendas saem da média', async () => {
    // pA vende de 9 em 9: com piso 5 e sensibilidade 2 nada muda (limite 18). pBig continua sem a venda de 10.000.
    await asUser(a.admin, 'SELECT app.set_stock_minmax_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ sensitivity: 50, floor: 999999, minSales: 5, autoEnabled: true })]);
    expect(await settings()).toMatchObject({ sensitivity: 50, floor: 999999, minSales: 5, autoEnabled: true });
    // Com o piso lá em cima, a venda de 10.000 volta a contar: média 10.035 → 10035 ÷ 30 × 5 = 1672,5 → 1673.
    expect(await preview()).toMatchObject({ up: 1, changed: 1 });
    await save();
    expect(await level(pBig)).toMatchObject({ minimum: 1673, maximum: 3345, average: 10035 });
    await asUser(a.admin, 'SELECT app.set_stock_minmax_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ sensitivity: 3, floor: 10, minSales: 5, autoEnabled: true })]);
    await save();
    expect(await level(pBig)).toMatchObject({ minimum: 6, maximum: 12 });
  });

  it('rotina: refaz o mínimo e o máximo quando a curva é recalculada, só com a rotina ligada', async () => {
    await setRule(null, subMain, { ...DAYS, aMin: 7, aMax: 14 });
    // "Recalcular agora" com a rotina ligada: a curva de pA continua A (média 90) e o mínimo acompanha os dias novos.
    await asUser(a.admin, 'SELECT app.product_abc_recalculate_now($1)', [a.branch1.id]);
    expect(await level(pA)).toMatchObject({ minimum: 21, maximum: 42, curve: 'A' });
    expect((await events(pA)).at(-1)).toMatchObject({ to_minimum: 21, to_maximum: 42, reason: 'routine' });
    // Rotina desligada: o recálculo não mexe no gravado.
    await asUser(a.admin, 'SELECT app.set_stock_minmax_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ sensitivity: 3, floor: 10, minSales: 5, autoEnabled: false })]);
    await setRule(null, subMain, DAYS);
    await asUser(a.admin, 'SELECT app.product_abc_recalculate_now($1)', [a.branch1.id]);
    expect(await level(pA)).toMatchObject({ minimum: 21, maximum: 42 });
    // Rotina de hora em hora: religada, roda quando alguma curva da filial vence.
    await asUser(a.admin, 'SELECT app.set_stock_minmax_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ sensitivity: 3, floor: 10, minSales: 5, autoEnabled: true })]);
    await ownerPool.query('UPDATE product_abc_setting SET a_ran_at = now() - interval \'400 days\' WHERE branch_id = $1', [a.branch1.id]);
    const ran = await worker(new Date());
    expect(ran.runs).toBeGreaterThanOrEqual(1);
    expect(await level(pA)).toMatchObject({ minimum: 15, maximum: 30 });
    expect((await events(pA)).at(-1)).toMatchObject({ reason: 'routine' });
    // Filial que nunca gravou continua sem nada.
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_stock_level WHERE branch_id = $1', [a.branch2.id])).rows[0].n).toBe(0);
  });

  it('motivos de quem fica sem mínimo e máximo: sem curva, sem subcategoria, sem dias', async () => {
    let before = (await settings()).gaps;
    const moved = async (expected) => {
      const now = (await settings()).gaps;
      const diff = Object.fromEntries(['noCurve', 'noCategory', 'noDays', 'ready'].map((key) => [key, now[key] - before[key]]));
      expect(diff).toEqual({ noCurve: 0, noCategory: 0, noDays: 0, ready: 0, ...expected });
      before = now;
    };
    const product = await newProduct('Motivo');
    await moved({ noCurve: 1 });
    await curve(product, 'B');
    await moved({ noCurve: -1, noCategory: 1 });
    const sub = await category(middle, 3, 'Motivo');
    await place(product, sub);
    await moved({ noCategory: -1, noDays: 1 });
    // A exceção só desta filial já basta.
    await setRule(a.branch1.id, sub, DAYS);
    await moved({ noDays: -1, ready: 1 });
    // Travado à mão tem os seus valores: sai da conta.
    await lock(product, { minimum: 1, maximum: 2 });
    await moved({ ready: -1 });
    expect(before.curveRan).toBe(true);
    // Filial com a curva nunca calculada.
    await ownerPool.query('UPDATE product_abc_setting SET a_ran_at = NULL WHERE branch_id = $1', [a.branch2.id]);
    expect((await settings(a.admin, a.branch2.id)).gaps).toMatchObject({ curveRan: false, ready: 0 });
  });

  it('auditoria: um registro por campo que mudou, com a média por dia, filtros e só o que a pessoa vê', async () => {
    const audit = async (branch = null, type = null, offset = 0, limit = 50, user = a.admin, product = pBig) =>
      (await asUser(user, 'SELECT app.product_stock_audit($1, $2, $3, $4, $5) AS r', [product, branch, type, offset, limit]))[0].r;
    // Uma venda a mais dentro dos mesmos limites: só a média muda, e isso também fica registrado.
    const before = await audit(null, 'average');
    const count = (await events(pBig)).length;
    await ownerPool.query('UPDATE product_stock_level SET average = average + 3 WHERE branch_id = $1 AND product_id = $2', [a.branch1.id, pBig]);
    expect(await save()).toMatchObject({ changed: 0 });
    expect(await events(pBig)).toHaveLength(count + 1);
    const after = await audit(null, 'average');
    expect(after.total).toBe(before.total + 1);
    // 38 ÷ 30 = 1,27 e 35 ÷ 30 = 1,17.
    expect(after.items[0]).toMatchObject({ field: 'average', from: 1.27, to: 1.17, reason: 'save', author: a.admin.name });
    expect(await audit(null, 'minimum')).toMatchObject({ total: (await audit()).items.filter((item) => item.field === 'minimum').length });
    // Gravar de novo sem nada novo não registra.
    await save();
    expect((await audit(null, 'average')).total).toBe(after.total);
    // Faceamento com validade: dois registros do mesmo tipo; páginas sem repetir.
    await asUser(a.admin, 'SELECT app.set_stock_shelf($1, $2::jsonb)', [a.branch1.id, JSON.stringify([{ productId: pBig, financing: 0, facing: 4, facingUntil: '2030-01-31' }])]);
    const shelf = await audit(a.branch1.id, 'facing');
    expect(shelf).toMatchObject({ total: 2, items: [{ field: 'facing', from: 0, to: 4, reason: 'shelf' }, { field: 'facing_until', from: null, to: '2030-01-31' }] });
    const first = await audit(null, null, 0, 1);
    const second = await audit(null, null, 1, 1);
    expect(first.total).toBe((await audit()).total);
    expect([first.items[0].field, second.items[0].field]).toEqual(['facing', 'facing_until']);
    // Trava antiga e curva entram; outra filial e outro cliente não veem nada.
    expect((await audit(null, 'lock', 0, 50, a.admin, pA)).items[0]).toMatchObject({ field: 'lock', from: true, to: false, reason: 'unlock' });
    await ownerPool.query(
      "INSERT INTO product_abc_event (economic_group_id, branch_id, product_id, from_curve, to_curve, quantity, working_days, monthly_average, period_days, occurred_at) VALUES ($1, $2, $3, 'B', 'A', 1, 30, 1, 30, now())",
      [a.group.id, a.branch1.id, pBig]);
    expect((await audit(null, 'curve')).items[0]).toMatchObject({ field: 'curve', from: 'B', to: 'A', reason: 'curve' });
    expect(await audit(a.branch2.id)).toEqual({ total: 0, items: [] });
    expect(await audit(null, null, 0, 50, b.admin)).toEqual({ total: 0, items: [] });
    await asUser(a.admin, 'SELECT app.set_stock_shelf($1, $2::jsonb)', [a.branch1.id, JSON.stringify([{ productId: pBig, financing: 0, facing: 0, facingUntil: null }])]);
  });

  it('cadastro do produto e lista por curva mostram o gravado', async () => {
    const levels = await asUser(a.admin, 'SELECT * FROM app.product_stock_levels($1)', [pA]);
    const here = levels.find((item) => item.branch_id === a.branch1.id);
    expect(here).toMatchObject({ minimum: 15, maximum: 30, locked: false, curve: 'A', min_days: 5, max_days: 10, can_manage: true });
    expect(Number(here.average)).toBe(90);
    expect(Number(here.curve_average)).toBeGreaterThan(0);
    expect(Number(here.stock)).toBe(12);
    expect(here.history[0]).toMatchObject({ reason: 'routine', toMinimum: 15, toMaximum: 30 });
    expect(here.history.length).toBeLessThanOrEqual(10);
    expect(levels.find((item) => item.branch_id === a.branch2.id)).toMatchObject({ minimum: 0, maximum: 0, financing: 0, facing: 0, locked: false, history: [] });
    expect(await asUser(b.admin, 'SELECT * FROM app.product_stock_levels($1)', [pA])).toEqual([]);
    const listed = await asUser(a.admin, 'SELECT * FROM app.product_abc_products($1, $2, NULL)', [a.branch1.id, 'A']);
    const found = listed.find((item) => item.product_id === pA);
    expect(found).toMatchObject({ minimum: 15, maximum: 30, locked: false });
    expect(Number(found.stock)).toBe(12);
  });
});
