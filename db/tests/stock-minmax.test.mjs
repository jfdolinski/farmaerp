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
const category = async (parent, level, name, group = a.group.id) => (await ownerPool.query(
  'INSERT INTO product_category (economic_group_id, parent_id, level, name) VALUES ($1, $2, $3, $4) RETURNING id', [group, parent, level, `${name} ${tag()}`])).rows[0].id;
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
    expect(main.path).toMatch(/^Departamento .* › Categoria .* › Com dias /);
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
    const stored = (await ownerPool.query('SELECT branch_id, deleted_at FROM stock_coverage_rule WHERE category_id = $1 ORDER BY created_at', [subMain])).rows;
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

describe('mínimo e máximo', () => {
  it('média limpa por dia × dias da curva, arredondando para cima', async () => {
    const result = await simulate();
    expect(result).toMatchObject({ periodDays: 30, workingDays: 30 });
    // A: 90 ÷ 30 = 3 por dia; 3 × 5 = 15 e 3 × 10 = 30. Estoque 12: abaixo do mínimo.
    expect(row(result, pA)).toMatchObject({ curve: 'A', average: 90, daysSource: 'group', minDays: 5, maxDays: 10, minimum: 15, maximum: 30, stock: 12, status: 'below' });
    expect(row(result, pA).path).toMatch(/› Com dias /);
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
