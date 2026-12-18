import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Curva ABC de produtos por filial: quantidade vendida, dias úteis do expediente, faixas e recálculo por curva.

let a;
let b;
let session;
let operator;
let clockMs = Date.now();
let sequence = 0;
let saleNumber = 700000 + randomInt(9000);
const DAY = 86400000;
const NOW = new Date('2026-11-27T12:00:00Z');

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
/** CPF com dígitos certos, gerado ao acaso (não é de ninguém de propósito). */
function cpf() {
  const digits = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(digits).size === 1) digits[0] = (digits[0] + 1) % 10;
  for (const size of [9, 10]) {
    const sum = digits.slice(0, size).reduce((total, digit, index) => total + digit * (size + 1 - index), 0);
    const rest = (sum * 10) % 11;
    digits.push(rest === 10 ? 0 : rest);
  }
  return digits.join('');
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
const asWorker = (sql, params) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'abc', true)"), sql, params);
async function push(entries, terminal = a.terminal1) {
  const rows = await run((c) => setTerminal(c, terminal.id), 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(entries.map(([kind, payload]) => {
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
/** Venda do PDV na filial 1 com a quantidade do produto, na data dada. Devolve a venda e o item. */
async function sell(product, quantity, soldAt) {
  saleNumber += 1;
  const id = uuidV7();
  const item = uuidV7();
  const total = quantity * 10;
  const results = await push([['sale', {
    id, number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null, quote_id: null,
    sold_at: soldAt.toISOString(), fiscal_model: '65',
    items: [{ id: item, line: 1, product_id: product, quantity, unit_price: 10, discount: 0, total }],
    payments: [{ id: uuidV7(), method: 'cash', amount: total }], subtotal: total, discount_total: 0, total,
  }]]);
  if (results[0].status !== 'applied') throw new Error(JSON.stringify(results[0]));
  return { id, item };
}
const daysAgo = (days) => new Date(NOW.getTime() - days * DAY);
const recalc = async (curve, at = NOW, branch = a.branch1.id) =>
  (await ownerPool.query('SELECT app.product_abc_recalculate($1, $2, $3) AS n', [branch, curve, at])).rows[0].n;
const curveOf = async (product, branch = a.branch1.id) =>
  (await ownerPool.query(
    'SELECT curve, quantity::float8 AS quantity, working_days::float8 AS days, monthly_average::float8 AS average FROM product_abc WHERE product_id = $1 AND branch_id = $2 AND deleted_at IS NULL',
    [product, branch],
  )).rows[0] ?? null;
const events = async (product) =>
  (await ownerPool.query('SELECT from_curve, to_curve FROM product_abc_event WHERE product_id = $1 ORDER BY occurred_at, created_at', [product])).rows;
const workingDays = async (branch, from, to) =>
  Number((await ownerPool.query('SELECT app.branch_working_days($1, $2::date, $3::date) AS d', [branch, from, to])).rows[0].d);
const category = async (parent, level, name) => (await ownerPool.query(
  'INSERT INTO product_category (economic_group_id, parent_id, level, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, parent, level, `${name} ${tag()}`])).rows[0].id;
const SETTINGS = { periodDays: 120, aMin: 10, bMin: 5, cMin: 2, dMin: 0.01, aIntervalDays: 7, bIntervalDays: 5, cIntervalDays: 3, dIntervalDays: 2 };
const OPEN = { sunday: 'full', monday: 'full', tuesday: 'full', wednesday: 'full', thursday: 'full', friday: 'full', saturday: 'full', holiday: 'full' };

let manager;
let pA;
let pB;
let pC;
let pD;
let pOld;
let pReturned;
let pCanceled;
let pImported;
let pToday;
let subcategory;
let middleCategory;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  operator = a.admin;
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Gerente ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2), ($1, $3)', [manager.id, a.branch1.id, a.branch2.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: daysAgo(300).toISOString(), opening_float: 0 }]]);
  const department = await category(null, 1, 'Departamento');
  middleCategory = await category(department, 2, 'Categoria');
  subcategory = await category(middleCategory, 3, 'Subcategoria');
  [pA, pB, pC, pD, pOld, pReturned, pCanceled, pImported, pToday] = await Promise.all(
    ['A', 'B', 'C', 'D', 'Antigo', 'Devolvido', 'Cancelado', 'Importado', 'Hoje'].map((name) => newProduct(name)));
  await ownerPool.query('UPDATE product SET category_id = $1 WHERE id = $2', [subcategory, pD]);
  // Padrão: 120 dias, todos úteis. Média mensal = quantidade ÷ 120 × 30 = quantidade ÷ 4.
  await sell(pA, 25, daysAgo(1));
  await sell(pA, 15, daysAgo(100));
  await sell(pB, 20, daysAgo(10));
  await sell(pC, 8, daysAgo(50));
  await sell(pD, 1, daysAgo(119));
  // Fora do período.
  await sell(pOld, 100, daysAgo(130));
  // Hoje não entra: o período termina ontem (D-1).
  await sell(pToday, 40, new Date(NOW.getTime() - 3600000));
  // Devolução desconta: 20 vendidas - 13 devolvidas = 7 (média 1,75: D).
  const returned = await sell(pReturned, 20, daysAgo(30));
  const returnId = (await ownerPool.query(
    `INSERT INTO sale_return (economic_group_id, branch_id, terminal_id, cash_session_id, sale_id, number, code, operator_id, reason, destination, returned_at, total)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'Teste', 'credit', $9, 130) RETURNING id`,
    [a.group.id, a.branch1.id, a.terminal1.id, session, returned.id, saleNumber, `D1-${String(saleNumber).padStart(6, '0')}`, operator.id, daysAgo(20)],
  )).rows[0].id;
  await ownerPool.query('INSERT INTO sale_return_item (economic_group_id, sale_return_id, sale_item_id, quantity, amount) VALUES ($1, $2, $3, 13, 130)', [a.group.id, returnId, returned.item]);
  // Venda cancelada não conta.
  const canceled = await sell(pCanceled, 40, daysAgo(5));
  await ownerPool.query("UPDATE sale SET canceled_at = $2, cancel_reason = 'Cancelada no teste da curva' WHERE id = $1", [canceled.id, daysAgo(5)]);
  // Venda importada do sistema anterior conta: 8 (C).
  const job = (await ownerPool.query(
    "INSERT INTO document_import (economic_group_id, file_name, size_bytes, received_bytes, status, created_by) VALUES ($1, 'abc.zip', 1, 1, 'done', $2) RETURNING id",
    [a.group.id, a.admin.id],
  )).rows[0].id;
  const importedSale = (await ownerPool.query(
    `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml)
     VALUES ($1, $2, $3, $4, '65', 1, $5, $6, 80, 0, 80, 0, $7) RETURNING id`,
    [a.group.id, a.branch1.id, job, String(randomInt(1e9)).padStart(44, '7'), 1 + randomInt(1e6), daysAgo(40), `<nfeProc>${'<x/>'.repeat(40)}</nfeProc>`],
  )).rows[0].id;
  await ownerPool.query(
    'INSERT INTO imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total) VALUES ($1, $2, 1, $3, 8, 10, 0, 80)',
    [a.group.id, importedSale, pImported],
  );
});
afterAll(closePools);

describe('dias úteis', () => {
  it('feriados nacionais: fixos, Sexta-feira Santa e Consciência Negra desde 2024', async () => {
    const names = (await ownerPool.query(
      "SELECT app.national_holiday(d::date) AS n FROM unnest(ARRAY['2026-04-03', '2025-04-18', '2026-12-25', '2026-11-20', '2023-11-20', '2026-06-10']) AS d",
    )).rows.map((row) => row.n);
    expect(names).toEqual(['Sexta-feira Santa', 'Sexta-feira Santa', 'Natal', 'Consciência Negra', null, null]);
  });

  it('sem expediente gravado, todo dia vale 1', async () => {
    expect(await workingDays(a.branch2.id, '2026-05-26', '2026-11-21')).toBe(180);
  });

  it('exemplo do pedido: 180 dias, 25 domingos fechados, 26 sábados e 4 feriados em meio período = 140', async () => {
    await asUser(manager, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ ...OPEN, sunday: 'closed', saturday: 'half', holiday: 'half' })]);
    // De 26/05 a 21/11/2026: feriados em dia de semana em 07/09, 12/10, 02/11 e 20/11; 15/11 cai no domingo (continua fechado).
    expect(await workingDays(a.branch1.id, '2026-05-26', '2026-11-21')).toBe(140);
  });

  it('feriado cadastrado: o da filial vale só nela; o do grupo vale em todas', async () => {
    const local = (await asUser(manager, 'SELECT app.add_holiday($1, $2, $3) AS id', [a.branch1.id, '2026-07-15', '  Aniversário da cidade  ']))[0].id;
    expect(await workingDays(a.branch1.id, '2026-05-26', '2026-11-21')).toBe(139.5);
    expect(await workingDays(a.branch2.id, '2026-05-26', '2026-11-21')).toBe(180);
    await asUser(a.admin, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch2.id, JSON.stringify({ ...OPEN, holiday: 'closed' })]);
    expect(await workingDays(a.branch2.id, '2026-05-26', '2026-11-21')).toBe(175);
    // Feriado do grupo: só quem configura em todas as filiais.
    await expect(asUser(manager, 'SELECT app.add_holiday(NULL, $1, $2)', ['2026-07-09', 'Revolução Constitucionalista'])).rejects.toSatisfy(hasCode('FA002'));
    const state = (await asUser(a.admin, 'SELECT app.add_holiday(NULL, $1, $2) AS id', ['2026-07-09', 'Revolução Constitucionalista']))[0].id;
    expect(await workingDays(a.branch2.id, '2026-05-26', '2026-11-21')).toBe(174);
    expect(await workingDays(a.branch1.id, '2026-05-26', '2026-11-21')).toBe(139);
    // Repetido ou em cima de um nacional: recusa.
    await expect(asUser(manager, 'SELECT app.add_holiday($1, $2, $3)', [a.branch1.id, '2026-07-15', 'De novo'])).rejects.toSatisfy(hasCode('FA586'));
    await expect(asUser(manager, 'SELECT app.add_holiday($1, $2, $3)', [a.branch1.id, '2026-07-09', 'Já é do grupo'])).rejects.toSatisfy(hasCode('FA586'));
    await expect(asUser(a.admin, 'SELECT app.add_holiday(NULL, $1, $2)', ['2026-12-25', 'Natal'])).rejects.toSatisfy(hasCode('FA586'));
    await expect(asUser(manager, 'SELECT app.add_holiday($1, $2, $3)', [a.branch1.id, '2026-08-01', ''])).rejects.toSatisfy(hasCode('FA585'));
    const listed = await asUser(manager, 'SELECT * FROM app.holidays(2026)');
    expect(listed.filter((row) => row.is_national)).toHaveLength(10);
    expect(listed.filter((row) => !row.is_national).map((row) => [row.name, row.can_manage])).toEqual([
      ['REVOLUÇÃO CONSTITUCIONALISTA', false], ['ANIVERSÁRIO DA CIDADE', true],
    ]);
    // Tirar é exclusão lógica; o gerente da filial não tira o do grupo.
    await expect(asUser(manager, 'SELECT app.remove_holiday($1)', [state])).rejects.toSatisfy(hasCode('FA002'));
    await asUser(manager, 'SELECT app.remove_holiday($1)', [local]);
    await asUser(a.admin, 'SELECT app.remove_holiday($1)', [state]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM holiday WHERE id = ANY ($1) AND deleted_at IS NOT NULL', [[local, state]])).rows[0].n).toBe(2);
    expect(await workingDays(a.branch1.id, '2026-05-26', '2026-11-21')).toBe(140);
    // Volta ao expediente aberto para os testes de curva.
    await asUser(manager, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify(OPEN)]);
  });

  it('expediente: só quem configura a curva na filial; valor fora da lista é recusado', async () => {
    await expect(asUser(a.oneBranchUser, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify(OPEN)])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(manager, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch2.id, JSON.stringify(OPEN)])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(b.admin, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify(OPEN)])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(manager, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ ...OPEN, monday: 'quarter' })])).rejects.toSatisfy(hasCode('FA585'));
  });
});

describe('padrões e cálculo', () => {
  it('filial sem parâmetros usa os padrões: 120 dias; A 10, B 5, C 2, D 0,01; recálculo 7, 5, 3 e 2 dias', async () => {
    const s = (await ownerPool.query('SELECT (app.product_abc_setting_of($1)).*', [a.branch1.id])).rows[0];
    expect(s).toMatchObject({ id: null, period_days: 120, a_interval_days: 7, b_interval_days: 5, c_interval_days: 3, d_interval_days: 2 });
    expect([s.a_min, s.b_min, s.c_min, s.d_min].map(Number)).toEqual([10, 5, 2, 0.01]);
  });

  it('cada curva na sua vez, pela média mensal (quantidade ÷ dias úteis × 30)', async () => {
    expect(await recalc('A')).toBe(1);
    expect(await curveOf(pA)).toEqual({ curve: 'A', quantity: 40, days: 120, average: 10 });
    expect(await curveOf(pB)).toBeNull();
    expect(await recalc('B')).toBe(1);
    expect(await curveOf(pB)).toEqual({ curve: 'B', quantity: 20, days: 120, average: 5 });
    expect(await recalc('C')).toBe(2);
    expect(await curveOf(pC)).toMatchObject({ curve: 'C', average: 2 });
    expect(await curveOf(pImported)).toMatchObject({ curve: 'C', quantity: 8 });
    expect(await recalc('D')).toBe(2);
    expect(await curveOf(pD)).toEqual({ curve: 'D', quantity: 1, days: 120, average: 0.25 });
    expect(await curveOf(pReturned)).toMatchObject({ curve: 'D', quantity: 7, average: 1.75 });
  });

  it('fora do período, vendido hoje e venda cancelada: sem curva', async () => {
    expect(await curveOf(pOld)).toBeNull();
    expect(await curveOf(pToday)).toBeNull();
    expect(await curveOf(pCanceled)).toBeNull();
  });

  it('a outra filial não recebe curva das vendas desta', async () => {
    for (const curve of ['A', 'B', 'C', 'D']) expect(await recalc(curve, NOW, a.branch2.id)).toBe(0);
    expect(await curveOf(pA, a.branch2.id)).toBeNull();
  });

  it('recalcular de novo não muda nada nem repete o histórico', async () => {
    for (const curve of ['A', 'B', 'C', 'D']) expect(await recalc(curve)).toBe(0);
    expect(await events(pA)).toEqual([{ from_curve: null, to_curve: 'A' }]);
  });

  it('expediente menor aumenta a média: com meio período na semana e fechada no fim de semana, o B (20 unidades) vira A', async () => {
    const short = { sunday: 'closed', monday: 'half', tuesday: 'half', wednesday: 'half', thursday: 'half', friday: 'half', saturday: 'closed', holiday: 'closed' };
    await asUser(manager, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify(short)]);
    const days = await workingDays(a.branch1.id, '2026-07-29', '2026-11-25');
    expect(days).toBeLessThan(45);
    expect(await recalc('B')).toBeGreaterThanOrEqual(1);
    const row = await curveOf(pB);
    expect(row.curve).toBe('A');
    expect(row.days).toBe(days);
    expect(row.average).toBeCloseTo((20 / days) * 30, 3);
    await asUser(manager, 'SELECT app.set_branch_calendar($1, $2::jsonb)', [a.branch1.id, JSON.stringify(OPEN)]);
    for (const curve of ['A', 'B', 'C', 'D']) await recalc(curve);
    expect(await curveOf(pB)).toMatchObject({ curve: 'B', average: 5 });
    expect(await curveOf(pC)).toMatchObject({ curve: 'C', days: 120 });
    expect(await curveOf(pImported)).toMatchObject({ curve: 'C' });
    expect(await events(pB)).toEqual([{ from_curve: null, to_curve: 'B' }, { from_curve: 'B', to_curve: 'A' }, { from_curve: 'A', to_curve: 'B' }]);
  });
});

describe('faixas por subcategoria', () => {
  it('a subcategoria com faixas próprias classifica os seus produtos por elas', async () => {
    await asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, subcategory, JSON.stringify({ aMin: 0.2, bMin: 0.15, cMin: 0.1, dMin: 0.05 })]);
    expect(await recalc('D')).toBe(1);
    expect(await curveOf(pD)).toMatchObject({ curve: 'A', average: 0.25 });
    // O que não é da subcategoria continua nas faixas da filial.
    expect(await curveOf(pReturned)).toMatchObject({ curve: 'D' });
    const rules = await asUser(manager, 'SELECT * FROM app.product_abc_category_rules($1)', [a.branch1.id]);
    expect(rules).toHaveLength(1);
    expect(rules[0]).toMatchObject({ category_id: subcategory, a_min: '0.20', d_min: '0.05' });
    expect(rules[0].path.split(' › ')).toHaveLength(3);
  });

  it('trocar as faixas atualiza a mesma exceção; tirar volta às da filial', async () => {
    await asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, subcategory, JSON.stringify({ aMin: 30, bMin: 20, cMin: 0.2, dMin: 0.05 })]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_abc_category_rule WHERE category_id = $1', [subcategory])).rows[0].n).toBe(1);
    expect(await recalc('A')).toBe(1);
    expect(await curveOf(pD)).toMatchObject({ curve: 'C' });
    await asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, NULL)', [a.branch1.id, subcategory]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_abc_category_rule WHERE category_id = $1 AND deleted_at IS NOT NULL', [subcategory])).rows[0].n).toBe(1);
    expect(await recalc('C')).toBe(1);
    expect(await curveOf(pD)).toMatchObject({ curve: 'D' });
    expect((await asUser(manager, 'SELECT * FROM app.product_abc_category_rules($1)', [a.branch1.id]))[0].a_min).toBeNull();
  });

  it('só subcategoria (último nível), faixas em ordem e quem configura a filial', async () => {
    const rule = JSON.stringify({ aMin: 10, bMin: 5, cMin: 2, dMin: 1 });
    await expect(asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, middleCategory, rule])).rejects.toSatisfy(hasCode('FA587'));
    await expect(asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, subcategory, JSON.stringify({ aMin: 5, bMin: 5, cMin: 2, dMin: 1 })])).rejects.toSatisfy(hasCode('FA584'));
    await expect(asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, subcategory, JSON.stringify({ aMin: 10, bMin: 5, cMin: 2, dMin: 0 })])).rejects.toSatisfy(hasCode('FA584'));
    await expect(asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch2.id, subcategory, rule])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.oneBranchUser, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, subcategory, rule])).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('parâmetros e telas', () => {
  it('o gerente troca os parâmetros da filial dele; a lista traz período, dias úteis e contagem', async () => {
    await asUser(manager, 'SELECT app.set_product_abc_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ ...SETTINGS, dMin: 0.5 })]);
    const rows = await asUser(manager, 'SELECT * FROM app.product_abc_settings()');
    const mine = rows.find((row) => row.branch_id === a.branch1.id);
    expect(mine).toMatchObject({ period_days: 120, d_min: '0.50', a_count: 1, b_count: 1, c_count: 2, d_count: 2, can_manage: true });
    expect(Number(mine.working_days)).toBe(120);
    expect(mine.calendar).toEqual(OPEN);
    // O gerente só da filial 1 não vê as outras; o administrador vê e configura todas.
    expect(rows).toHaveLength(1);
    expect((await asUser(a.admin, 'SELECT * FROM app.product_abc_settings()')).map((row) => row.can_manage)).toEqual([true, true, true]);
    // Abaixo da faixa D (0,5): o D de média 0,25 fica sem curva e sai da lista.
    expect(await recalc('D')).toBe(1);
    expect(await curveOf(pD)).toMatchObject({ curve: null });
    expect((await events(pD)).at(-1)).toEqual({ from_curve: 'D', to_curve: null });
    const listed = await asUser(manager, 'SELECT * FROM app.product_abc_products($1, NULL, NULL)', [a.branch1.id]);
    expect(listed.map((row) => row.product_id)).toEqual([pA, pB, pC, pImported, pReturned].sort((x, y) => listed.findIndex((r) => r.product_id === x) - listed.findIndex((r) => r.product_id === y)));
    expect(listed).toHaveLength(5);
    expect(listed[0]).toMatchObject({ product_id: pA, curve: 'A' });
    expect(await asUser(manager, "SELECT * FROM app.product_abc_products($1, 'D', NULL)", [a.branch1.id])).toHaveLength(1);
    expect(await asUser(manager, "SELECT * FROM app.product_abc_products($1, NULL, 'devolvido')", [a.branch1.id])).toHaveLength(1);
    await asUser(manager, 'SELECT app.set_product_abc_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify(SETTINGS)]);
    // Sem curva volta a ter curva na vez da faixa em que se encaixa.
    expect(await recalc('D')).toBe(1);
    expect(await curveOf(pD)).toMatchObject({ curve: 'D' });
  });

  it('parâmetros inválidos e quem não pode', async () => {
    const save = (user, branch, data) => asUser(user, 'SELECT app.set_product_abc_settings($1, $2::jsonb)', [branch, JSON.stringify(data)]);
    await expect(save(manager, a.branch1.id, { ...SETTINGS, periodDays: 3 })).rejects.toSatisfy(hasCode('FA584'));
    await expect(save(manager, a.branch1.id, { ...SETTINGS, aIntervalDays: 0 })).rejects.toSatisfy(hasCode('FA584'));
    await expect(save(manager, a.branch1.id, { ...SETTINGS, bMin: 12 })).rejects.toSatisfy(hasCode('FA584'));
    await expect(save(manager, a.branch1.id, { ...SETTINGS, cMin: '2' })).rejects.toSatisfy(hasCode('FA584'));
    await expect(save(manager, a.branch1.id, { ...SETTINGS, dMin: 0.001 })).rejects.toSatisfy(hasCode('FA584'));
    await expect(save(manager, a.branch2.id, SETTINGS)).rejects.toSatisfy(hasCode('FA002'));
    await expect(save(a.oneBranchUser, a.branch1.id, SETTINGS)).rejects.toSatisfy(hasCode('FA002'));
    await expect(save(b.admin, a.branch1.id, SETTINGS)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('curva do produto por filial com o histórico; outro grupo e quem não vê produtos não enxergam', async () => {
    const rows = await asUser(manager, 'SELECT * FROM app.product_abc_curves($1)', [pB]);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ branch_id: a.branch1.id, curve: 'B' });
    expect(rows[0].history.map((entry) => entry.to)).toEqual(['B', 'A', 'B']);
    expect(await asUser(b.admin, 'SELECT * FROM app.product_abc_curves($1)', [pB])).toEqual([]);
    expect(await asUser(a.oneBranchUser, 'SELECT * FROM app.product_abc_curves($1)', [pB])).toEqual([]);
    expect(await asUser(b.admin, 'SELECT * FROM app.product_abc_products($1, NULL, NULL)', [a.branch1.id])).toEqual([]);
    expect(await asUser(a.oneBranchUser, 'SELECT * FROM app.product_abc_settings()')).toEqual([]);
    expect(await asUser(b.admin, 'SELECT id FROM v_product_abc')).toEqual([]);
    expect(await asUser(b.admin, 'SELECT id FROM v_product_abc_event')).toEqual([]);
    expect((await asUser(manager, 'SELECT id FROM v_product_abc')).length).toBeGreaterThan(0);
  });

  it('a pesquisa de produtos traz a curva de cada filial que a pessoa vê e filtra por curva', async () => {
    const search = (user, curve) => asUser(user, 'SELECT id, curves FROM app.search_products($1, 200, false, NULL, $2)', ['', curve]);
    const all = await search(manager, null);
    expect(all.find((row) => row.id === pB).curves).toEqual([{ branch: a.branch1.name, curve: 'B' }]);
    expect(all.find((row) => row.id === pOld).curves).toEqual([]);
    expect((await search(manager, 'A')).map((row) => row.id)).toEqual([pA]);
    expect((await search(manager, 'C')).map((row) => row.id).sort()).toEqual([pC, pImported].sort());
    const none = (await search(manager, 'none')).map((row) => row.id);
    expect(none).toEqual(expect.arrayContaining([pOld, pToday, pCanceled]));
    expect(none).not.toContain(pA);
    // Quem não vê produtos na filial não recebe a curva dela; outro grupo não vê nada.
    expect((await search(a.oneBranchUser, null)).every((row) => row.curves.length === 0)).toBe(true);
    expect(await search(a.oneBranchUser, 'A')).toEqual([]);
    expect(await search(b.admin, 'A')).toEqual([]);
  });

  it('a curva desce ao caixa nos dados do produto, só a da filial do terminal; mudar de curva marca a sincronização', async () => {
    const data = async (branch, product) =>
      (await ownerPool.query('SELECT data FROM app.pdv_product_data($1, $2::uuid[])', [branch, [product]])).rows[0].data;
    expect((await data(a.branch1.id, pB)).abc_curve).toBe('B');
    expect((await data(a.branch1.id, pOld)).abc_curve).toBeNull();
    const marks = async (product) => (await ownerPool.query(
      "SELECT xid::text AS xid FROM sync_change WHERE entity = 'product' AND entity_id = $1 AND branch_id = $2 AND deleted_at IS NULL", [product, a.branch1.id])).rows[0]?.xid;
    const before = await marks(pD);
    // Sem mudar de curva, não marca; mudando (D sai da faixa), marca.
    await recalc('D');
    expect(await marks(pD)).toBe(before);
    await asUser(manager, 'SELECT app.set_product_abc_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify({ ...SETTINGS, dMin: 0.5 })]);
    expect(await recalc('D')).toBe(1);
    expect(await marks(pD)).not.toBe(before);
    expect((await data(a.branch1.id, pD)).abc_curve).toBeNull();
    await asUser(manager, 'SELECT app.set_product_abc_settings($1, $2::jsonb)', [a.branch1.id, JSON.stringify(SETTINGS)]);
    expect(await recalc('D')).toBe(1);
    expect((await data(a.branch1.id, pD)).abc_curve).toBe('D');
  });

  it('"Recalcular agora" roda as quatro curvas; só quem configura a filial', async () => {
    await expect(asUser(a.oneBranchUser, 'SELECT app.product_abc_recalculate_now($1)', [a.branch1.id])).rejects.toSatisfy(hasCode('FA002'));
    const result = (await asUser(manager, 'SELECT app.product_abc_recalculate_now($1) AS r', [a.branch1.id]))[0].r;
    expect(result).toHaveProperty('changed');
    const s = (await ownerPool.query('SELECT a_ran_at, b_ran_at, c_ran_at, d_ran_at FROM product_abc_setting WHERE branch_id = $1', [a.branch1.id])).rows[0];
    expect(new Set([s.a_ran_at, s.b_ran_at, s.c_ran_at, s.d_ran_at].map((d) => d.toISOString())).size).toBe(1);
  });
});

describe('calculadora (simulação)', () => {
  // Período de 120 dias terminando na véspera do "agora" dos testes; expediente aberto todos os dias.
  const END = new Date(NOW.getTime() - DAY).toISOString().slice(0, 10);
  const BASE = { periodDays: 120, endOn: END, aMin: 10, bMin: 5, cMin: 2, dMin: 0.01, calendar: OPEN };
  const simulate = async (data, search = null, onlyChanged = false, user = manager, branch = a.branch1.id) =>
    (await asUser(user, 'SELECT app.product_abc_simulate($1, $2::jsonb, $3, $4) AS r', [branch, JSON.stringify(data), search, onlyChanged]))[0].r;
  const row = (result, product) => result.products.find((item) => item.id === product);
  const snapshot = async () => (await ownerPool.query(
    `SELECT (SELECT count(*)::int FROM product_abc_event WHERE branch_id = $1) AS events,
            (SELECT md5(string_agg(product_id::text || coalesce(curve, '-') || monthly_average::text, ',' ORDER BY product_id)) FROM product_abc WHERE branch_id = $1) AS curves,
            (SELECT md5(row(s.period_days, s.a_min, s.b_min, s.c_min, s.d_min)::text) FROM product_abc_setting s WHERE s.branch_id = $1 AND s.deleted_at IS NULL) AS setting,
            (SELECT md5(row(c.sunday, c.saturday, c.monday, c.holiday)::text) FROM branch_calendar c WHERE c.branch_id = $1 AND c.deleted_at IS NULL) AS calendar`,
    [a.branch1.id])).rows[0];

  it('refaz a conta com as vendas reais: período, dias úteis, média e curva de cada produto, sem gravar nada', async () => {
    const before = await snapshot();
    const result = await simulate(BASE);
    expect(result).toMatchObject({ periodDays: 120, periodTo: END, workingDays: 120, fullDays: 120, halfDays: 0, closedDays: 0 });
    expect(result.periodFrom).toBe(new Date(NOW.getTime() - 120 * DAY).toISOString().slice(0, 10));
    expect(row(result, pA)).toMatchObject({ quantity: 40, average: 10, simulatedCurve: 'A', categoryRule: false, aMin: 10, dMin: 0.01 });
    expect(row(result, pB)).toMatchObject({ quantity: 20, average: 5, simulatedCurve: 'B' });
    expect(row(result, pC)).toMatchObject({ quantity: 8, average: 2, simulatedCurve: 'C' });
    expect(row(result, pD)).toMatchObject({ quantity: 1, average: 0.25, simulatedCurve: 'D' });
    expect(row(result, pReturned)).toMatchObject({ quantity: 7, average: 1.75, simulatedCurve: 'D' });
    expect(row(result, pImported)).toMatchObject({ quantity: 8, simulatedCurve: 'C' });
    // A curva de hoje é a gravada.
    expect(row(result, pA).currentCurve).toBe((await curveOf(pA))?.curve ?? null);
    // Cancelada e vendida depois do fim do período: sem venda na conta.
    for (const product of [pCanceled, pToday]) expect(row(result, product)?.quantity ?? 0).toBe(0);
    // As contagens fecham com o total, e a lista vem da maior média para a menor.
    const sum = (counts) => counts.A + counts.B + counts.C + counts.D + counts.none;
    expect(sum(result.simulated)).toBe(result.total);
    expect(sum(result.current)).toBe(result.total);
    expect(result.listed).toBe(result.total);
    const averages = result.products.map((item) => item.average);
    expect(averages).toEqual([...averages].sort((x, y) => y - x));
    expect(await snapshot()).toEqual(before);
  });

  it('faixas de teste mudam a curva simulada; "só os que mudam" e a busca filtram a lista, não as contagens', async () => {
    const result = await simulate({ ...BASE, aMin: 4, bMin: 2, cMin: 1, dMin: 0.5 });
    expect(row(result, pB).simulatedCurve).toBe('A');
    expect(row(result, pC).simulatedCurve).toBe('B');
    expect(row(result, pReturned).simulatedCurve).toBe('C');
    expect(row(result, pD).simulatedCurve).toBeNull();
    expect(result.mins).toEqual({ aMin: 4, bMin: 2, cMin: 1, dMin: 0.5 });
    const changed = await simulate({ ...BASE, aMin: 4, bMin: 2, cMin: 1, dMin: 0.5 }, null, true);
    expect(changed.total).toBe(result.total);
    expect(changed.changed).toBe(result.changed);
    expect(changed.listed).toBe(result.changed);
    expect(changed.products.every((item) => item.currentCurve !== item.simulatedCurve)).toBe(true);
    const name = (await ownerPool.query('SELECT display_name FROM product WHERE id = $1', [pC])).rows[0].display_name;
    const found = await simulate(BASE, name);
    expect(found.products.map((item) => item.id)).toEqual([pC]);
    expect(found.total).toBe(result.total);
  });

  it('expediente e período de teste: menos dias úteis aumentam a média; o período menor deixa vendas de fora', async () => {
    const result = await simulate({ ...BASE, calendar: { ...OPEN, sunday: 'closed', saturday: 'half', holiday: 'closed' } });
    expect(result.fullDays + result.halfDays + result.closedDays).toBe(120);
    expect(result.workingDays).toBe(result.fullDays + result.halfDays * 0.5);
    expect(result.workingDays).toBeLessThan(120);
    expect(row(result, pB).average).toBeGreaterThan(5);
    expect(row(result, pB).average).toBeCloseTo(20 / result.workingDays * 30, 4);
    // Sem o expediente nos dados, vale o gravado da filial.
    const saved = await simulate({ ...BASE, calendar: undefined });
    expect(saved.workingDays).toBe(await workingDays(a.branch1.id, saved.periodFrom, saved.periodTo));
    // 30 dias terminando 11 dias antes: a venda do B (10 dias atrás) e as do A ficam de fora.
    const short = await simulate({ ...BASE, periodDays: 30, endOn: new Date(NOW.getTime() - 11 * DAY).toISOString().slice(0, 10) });
    expect(short.workingDays).toBe(30);
    expect(row(short, pB)?.quantity ?? 0).toBe(0);
    expect(row(short, pReturned)).toMatchObject({ quantity: 7, average: 7 });
  });

  it('a exceção da subcategoria continua valendo na simulação', async () => {
    await asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, $3::jsonb)', [a.branch1.id, subcategory, JSON.stringify({ aMin: 0.2, bMin: 0.15, cMin: 0.1, dMin: 0.05 })]);
    const result = await simulate(BASE);
    expect(row(result, pD)).toMatchObject({ average: 0.25, simulatedCurve: 'A', categoryRule: true, aMin: 0.2, dMin: 0.05 });
    expect(row(result, pA)).toMatchObject({ categoryRule: false, aMin: 10 });
    await asUser(manager, 'SELECT app.set_product_abc_category_rule($1, $2, NULL)', [a.branch1.id, subcategory]);
  });

  it('dados inválidos e quem não pode', async () => {
    const tomorrow = new Date(Date.now() + DAY).toISOString().slice(0, 10);
    for (const data of [
      { ...BASE, periodDays: 6 }, { ...BASE, periodDays: 731 }, { ...BASE, periodDays: '120' }, { ...BASE, bMin: 12 }, { ...BASE, dMin: 0 },
      { ...BASE, endOn: tomorrow }, { ...BASE, endOn: '2026-02-31' }, { ...BASE, endOn: 'ontem' },
      { ...BASE, calendar: { ...OPEN, sunday: 'talvez' } }, { ...BASE, calendar: { sunday: 'full' } }, { ...BASE, calendar: 'full' },
    ]) {
      await expect(simulate(data)).rejects.toSatisfy(hasCode('FA584'));
    }
    await expect(asUser(manager, 'SELECT app.product_abc_simulate($1, $2::jsonb)', [a.branch1.id, '[]'])).rejects.toSatisfy(hasCode('FA584'));
    await expect(simulate(BASE, null, false, manager, a.branch2.id)).rejects.toSatisfy(hasCode('FA002'));
    await expect(simulate(BASE, null, false, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(simulate(BASE, null, false, b.admin)).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('rotina', () => {
  it('só a rotina roda; cada curva no seu intervalo', async () => {
    await expect(asUser(a.admin, 'SELECT app.product_abc_run_due(now())')).rejects.toSatisfy(hasCode('FA002'));
    const ran = async (branch) => (await ownerPool.query('SELECT a_ran_at, b_ran_at, c_ran_at, d_ran_at FROM product_abc_setting WHERE branch_id = $1', [branch])).rows[0];
    const start = new Date(Date.now() + 400 * DAY);
    await asWorker('SELECT app.product_abc_run_due($1)', [start]);
    const first = await ran(a.branch2.id);
    expect([first.a_ran_at, first.b_ran_at, first.c_ran_at, first.d_ran_at].map((d) => d.getTime())).toEqual(Array(4).fill(start.getTime()));
    // Dois dias depois: só a D (2 dias) venceu.
    const later = new Date(start.getTime() + 2 * DAY);
    await asWorker('SELECT app.product_abc_run_due($1)', [later]);
    const second = await ran(a.branch2.id);
    expect(second.d_ran_at.getTime()).toBe(later.getTime());
    expect([second.a_ran_at, second.b_ran_at, second.c_ran_at].map((d) => d.getTime())).toEqual(Array(3).fill(start.getTime()));
    // Longe das vendas, todo mundo ficou sem curva.
    expect(await curveOf(pA)).toMatchObject({ curve: null, quantity: 0 });
    // De que curva ele saiu depende do dia: o "Recalcular agora" de antes roda na data real, e com o
    // passar dos dias as vendas do teste (com data fixa) vão saindo do período.
    const last = (await events(pA)).at(-1);
    expect(last.to_curve).toBeNull();
    expect(last.from_curve).not.toBeNull();
  });
});
