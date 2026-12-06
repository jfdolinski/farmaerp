import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Contagem por amostra: regras do agendamento, montagem da lista com o motivo de cada produto,
// contagem cega no Suri Equipe, ajuste ou manutenção da diferença e acuracidade.

let a;
let b;
let counter;
let today;
let sub;
let category;
const p = {};

async function run(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const value = async (user, sql, params) => (await run(user, sql, params))[0].r;
const own = async (sql, params) => (await ownerPool.query(sql, params)).rows;

async function product(name, categoryId = null, stock = 0) {
  // Produto e código de barras principal na mesma transação (o banco confere no fim dela).
  const client = await ownerPool.connect();
  let id;
  let code;
  const barcode = `789${randomInt(1e9, 1e10)}`;
  try {
    await client.query('BEGIN');
    ({ id, code } = (await client.query(
      'INSERT INTO product (economic_group_id, display_name, category_id) VALUES ($1, $2, $3) RETURNING id, code', [a.group.id, name, categoryId])).rows[0]);
    await client.query('SELECT app.insert_product_barcode($1, $2, $3, true, true, true, true, NULL, NULL)', [a.group.id, id, barcode]);
    await client.query('COMMIT');
  } finally {
    client.release();
  }
  if (stock) await move(id, stock);
  return { id, code, barcode, name };
}
const move = (productId, quantity, batchId = null) => own(
  `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason)
   VALUES ($1, $2, $3, $4, 'adjustment', $5, 'teste')`, [a.group.id, a.branch1.id, productId, batchId, quantity]);
const balance = async (productId) => Number((await own(
  'SELECT COALESCE(sum(quantity), 0) AS q FROM stock_balance WHERE product_id = $1 AND branch_id = $2 AND deleted_at IS NULL', [productId, a.branch1.id]))[0].q);

let saleNumber = 100;
let session;
async function sale(productId, daysAgo = 0) {
  saleNumber += 1;
  const [{ id }] = await own(
    `INSERT INTO sale (economic_group_id, branch_id, terminal_id, cash_session_id, number, code, sold_by, sold_at, subtotal, discount_total, total)
     VALUES ($1, $2, $3, $4, $5, $6, $7, now() - make_interval(days => $8), 10, 0, 10) RETURNING id`,
    [a.group.id, a.branch1.id, a.terminal1.id, session, saleNumber, `1-${String(saleNumber).padStart(6, '0')}`, a.admin.id, daysAgo]);
  const [{ id: itemId }] = await own(
    'INSERT INTO sale_item (economic_group_id, sale_id, line, product_id, quantity, unit_price, total) VALUES ($1, $2, 1, $3, 1, 10, 10) RETURNING id',
    [a.group.id, id, productId]);
  return { id, itemId, code: `1-${String(saleNumber).padStart(6, '0')}` };
}
async function invoice(productId, number) {
  let key = '';
  for (let i = 0; i < 43; i += 1) key += i === 20 || i === 21 ? '5' : String(randomInt(10));
  let weight = 2;
  let sum = 0;
  for (let i = key.length - 1; i >= 0; i -= 1) {
    sum += Number(key[i]) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  key += String(11 - (sum % 11) >= 10 ? 0 : 11 - (sum % 11));
  const [{ id: supplier }] = await own('SELECT app.supplier_for_invoice($1, $2::jsonb) AS id', [
    a.group.id, JSON.stringify({ cnpj: '11222333000181', legalName: 'Fornecedor' })]);
  const [{ id }] = await own(
    `INSERT INTO purchase_invoice (economic_group_id, branch_id, supplier_id, access_key, series, number, issued_at, operation_type,
       purpose, environment, protocol_number, authorized_at, emitter_cnpj, emitter_name, products_total, invoice_total, status)
     VALUES ($1, $2, $3, $4, 1, $5, now(), 1, 1, 1, '135260000000077', now(), '11222333000181', 'Fornecedor', 1, 1, 'posted') RETURNING id`,
    [a.group.id, a.branch1.id, supplier, key, number]);
  const [{ id: itemId }] = await own(
    `INSERT INTO purchase_invoice_item (economic_group_id, branch_id, invoice_id, item_number, supplier_code, description, cfop, unit,
       quantity, unit_price, products_value, product_id, match_source)
     VALUES ($1, $2, $3, 1, $4, 'Item', '5102', 'UN', 1, 1, 1, $5, 'manual') RETURNING id`,
    [a.group.id, a.branch1.id, id, randomBytes(3).toString('hex'), productId]);
  return { id, itemId };
}

const ALL_RULES = () => ({
  subcategories: [{ categoryId: category, quantity: 2 }], noSale: { days: 30, quantity: 50 },
  canceledSales: true, returns: true, releasedInvoices: true, periodDays: 7,
});
const schedule = (overrides = {}) => ({
  branchId: a.branch1.id, name: 'Contagem da semana', assigneeId: counter.id, frequency: 'weekly', startOn: today, rules: ALL_RULES(), ...overrides,
});
const save = (user, data, id = null) => value(user, 'SELECT app.save_sample_count_schedule($1, $2::jsonb) AS r', [id, JSON.stringify(data)]);
const detail = (id, user = a.admin) => value(user, 'SELECT app.sample_count_detail($1) AS r', [id]);
const mine = (user = counter) => value(user, 'SELECT app.my_sample_counts() AS r');
const setItem = (itemId, quantity, user = counter) => value(user, 'SELECT app.set_sample_count_item($1, $2) AS r', [itemId, quantity]);
const resolve = (countId, items, action, user = a.admin) =>
  value(user, 'SELECT app.resolve_sample_count_items($1, $2, $3) AS r', [countId, items, action]);
const fails = (promise, code) => expect(promise).rejects.toSatisfy(hasCode(code));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await own('SELECT app.local_today()::text AS d'))[0].d;
  // Quem conta: perfil só com a permissão da contagem, na filial 1.
  const [{ id: roleId }] = await own("INSERT INTO role (economic_group_id, name) VALUES ($1, 'Contador') RETURNING id", [a.group.id]);
  await own("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'stock.sample_count'", [roleId]);
  [counter] = await own("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Contadora') RETURNING *", [a.group.id]);
  await own('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [counter.id, roleId]);
  await own('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [counter.id, a.branch1.id]);

  const cat = async (name, level, parent) => (await own(
    'INSERT INTO product_category (economic_group_id, parent_id, level, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, parent, level, name]))[0].id;
  const department = await cat('Perfumaria', 1, null);
  category = await cat('Cabelos', 2, department);
  sub = await cat('Shampoo', 3, category);

  p.s1 = await product('Shampoo 1', sub, 5);
  p.s2 = await product('Shampoo 2', sub, 5);
  p.s3 = await product('Shampoo 3', sub, 5);
  p.empty = await product('Shampoo sem saldo', sub, 0);
  p.sold = await product('Vendido ontem', null, 4);
  p.canceled = await product('Da venda cancelada', null, 2);
  p.returned = await product('Da devolução', null, 2);
  p.accepted = await product('Da nota aceita com divergência', null, 2);
  p.cost = await product('Do custo liberado', null, 2);
  p.plain = await product('Da nota sem liberação', null, 2);
  p.lot = await product('Com lote', null, 0);

  // Caixa aberto pelo terminal, para as vendas terem sessão.
  session = (await own('SELECT uuidv7() AS id'))[0].id;
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, a.terminal1.id);
    await client.query('SELECT app.pdv_push($1::jsonb)', [JSON.stringify([
      { id: session, sequence: 1, kind: 'cash_session_open', payload: { id: session, operator_id: a.admin.id, opened_at: new Date().toISOString(), opening_float: 0 } },
    ])]);
    await client.query('COMMIT');
  } finally {
    client.release();
  }
  // Todo produto com saldo vendeu ontem, menos os três shampoos (sem venda) — assim a regra "sem venda" é previsível.
  for (const key of ['sold', 'canceled', 'returned', 'accepted', 'cost', 'plain']) await sale(p[key].id, 1);
  await sale(p.s3.id, 45);
  const canceled = await sale(p.canceled.id, 2);
  p.canceled.saleCode = canceled.code;
  await own("UPDATE sale SET canceled_at = now(), canceled_by = $2, cancel_reason = 'Cliente desistiu' WHERE id = $1", [canceled.id, a.admin.id]);
  const returned = await sale(p.returned.id, 3);
  const [{ id: returnId }] = await own(
    `INSERT INTO sale_return (economic_group_id, branch_id, terminal_id, cash_session_id, sale_id, number, code, operator_id, reason, destination, returned_at, total)
     VALUES ($1, $2, $3, $4, $5, 900001, 'D1-900001', $6, 'Troca', 'cash', now(), 10) RETURNING id`,
    [a.group.id, a.branch1.id, a.terminal1.id, session, returned.id, a.admin.id]);
  await own('INSERT INTO sale_return_item (economic_group_id, sale_return_id, sale_item_id, quantity, amount) VALUES ($1, $2, $3, 1, 10)',
    [a.group.id, returnId, returned.itemId]);

  const accepted = await invoice(p.accepted.id, 7001);
  await own(
    `INSERT INTO purchase_checkin (economic_group_id, branch_id, invoice_id, status, counted_by, counted_at, accepted_by, accepted_at, accept_reason)
     VALUES ($1, $2, $3, 'accepted', $4, now(), $4, now(), 'Fornecedor vai repor')`, [a.group.id, a.branch1.id, accepted.id, a.admin.id]);
  const cost = await invoice(p.cost.id, 7002);
  await own(
    `INSERT INTO purchase_invoice_item_cost_release (economic_group_id, branch_id, item_id, product_id, entry_cost, average_cost, tolerance, reason, released_by)
     VALUES ($1, $2, $3, $4, 20, 10, 10, 'Tabela nova', $5)`, [a.group.id, a.branch1.id, cost.itemId, p.cost.id, a.admin.id]);
  await invoice(p.plain.id, 7003);
});
afterAll(closePools);

describe('contagem por amostra', () => {
  let scheduleId;
  let countId;
  let items;
  const item = (key) => items.find((i) => i.productId === p[key].id);

  it('o Gerente agenda, conta e ajusta pela contagem, sem o ajuste manual de estoque', async () => {
    const rows = await own(
      `SELECT p.code FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
        WHERE rp.role_id = $1 AND (p.code LIKE 'stock.sample%' OR p.code = 'stock.adjust') AND rp.deleted_at IS NULL ORDER BY 1`, [a.managerRole.id]);
    expect(rows.map((r) => r.code)).toEqual(['stock.sample_adjust', 'stock.sample_count', 'stock.sample_schedule']);
  });

  it('recusa agendamento sem permissão, com regra inválida, data passada ou quem não conta na filial', async () => {
    await fails(save(a.oneBranchUser, schedule()), 'FA002');
    await fails(save(a.admin, schedule({ rules: {} })), 'FA573');
    await fails(save(a.admin, schedule({ rules: { subcategories: [{ categoryId: category, quantity: 0 }] } })), 'FA573');
    await fails(save(a.admin, schedule({ rules: { subcategories: [{ categoryId: 'x', quantity: 1 }] } })), 'FA573');
    await fails(save(a.admin, schedule({ rules: { noSale: { days: 0, quantity: 5 } } })), 'FA573');
    await fails(save(a.admin, schedule({ rules: { returns: true, periodDays: 500 } })), 'FA573');
    await fails(save(a.admin, schedule({ startOn: '2020-01-01' })), 'FA005');
    await fails(save(a.admin, schedule({ frequency: 'yearly' })), 'FA005');
    await fails(save(a.admin, schedule({ name: ' ' })), 'FA005');
    await fails(save(a.admin, schedule({ assigneeId: a.oneBranchUser.id })), 'FA574');
    // Quem conta na filial 1 não conta na filial 2.
    await fails(save(a.admin, schedule({ branchId: a.branch2.id })), 'FA574');
    // Categoria de outro grupo.
    await fails(save(b.admin, { ...schedule(), branchId: b.branch1.id, assigneeId: b.admin.id }), 'FA573');
  });

  it('agenda, lista com o nome da categoria e mostra as opções da tela', async () => {
    scheduleId = await save(a.admin, schedule({ startOn: (await own("SELECT (app.local_today() + 3)::text AS d"))[0].d }));
    const [listed] = await value(a.admin, 'SELECT app.sample_count_schedules() AS r');
    expect(listed).toMatchObject({ id: scheduleId, name: 'Contagem da semana', assigneeName: 'Contadora', frequency: 'weekly', active: true });
    expect(listed.rules.subcategories).toEqual([{ categoryId: category, quantity: 2, categoryName: 'Cabelos' }]);
    expect(await value(b.admin, 'SELECT app.sample_count_schedules() AS r')).toEqual([]);
    expect(await value(a.oneBranchUser, 'SELECT app.sample_count_schedules() AS r')).toEqual([]);

    const options = await value(a.admin, 'SELECT app.sample_count_options() AS r');
    const branch = options.branches.find((x) => x.id === a.branch1.id);
    expect(branch.counters.map((c) => c.name)).toContain('Contadora');
    expect(options.branches.find((x) => x.id === a.branch2.id).counters.map((c) => c.name)).not.toContain('Contadora');
    expect(options.categories.map((c) => c.name)).toEqual(['Perfumaria', 'Perfumaria > Cabelos', 'Perfumaria > Cabelos > Shampoo']);
  });

  it('gera a contagem com o motivo de cada produto', async () => {
    await fails(value(a.oneBranchUser, 'SELECT app.generate_sample_count($1) AS r', [scheduleId]), 'FA002');
    countId = await value(a.admin, 'SELECT app.generate_sample_count($1) AS r', [scheduleId]);
    const view = await detail(countId);
    items = view.items;
    expect(view).toMatchObject({ name: 'Contagem da semana', status: 'open', assigneeName: 'Contadora', dueOn: today, canAdjust: true });
    const codes = (key) => item(key)?.reasons.map((r) => r.code);

    // Sem venda em 30 dias: os três shampoos (o 3 vendeu há 45 dias). Da categoria, dois dos três com saldo.
    const shampoos = ['s1', 's2', 's3'].map(codes);
    expect(shampoos.every((c) => c.includes('no_sale'))).toBe(true);
    expect(shampoos.filter((c) => c.includes('subcategory'))).toHaveLength(2);
    expect(item('s1').reasons.find((r) => r.code === 'no_sale').detail).toBeNull();
    expect(item('s3').reasons.find((r) => r.code === 'no_sale').detail).toMatch(/^\d{2}\/\d{2}\/\d{4}$/);
    const fromCategory = items.flatMap((i) => i.reasons).find((r) => r.code === 'subcategory');
    expect(fromCategory.detail).toBe('Cabelos');
    expect(item('empty')).toBeUndefined();
    expect(item('sold')).toBeUndefined();

    expect(item('canceled').reasons).toEqual([{ code: 'canceled_sale', detail: p.canceled.saleCode }]);
    expect(item('returned').reasons).toEqual([{ code: 'return', detail: 'D1-900001' }]);
    expect(item('accepted').reasons).toEqual([{ code: 'released_invoice', detail: '7001' }]);
    expect(item('cost').reasons).toEqual([{ code: 'released_invoice', detail: '7002' }]);
    // Nota que entrou sem precisar do supervisor não põe o produto na contagem.
    expect(item('plain')).toBeUndefined();
    expect(items).toHaveLength(7);

    // No mesmo dia não gera de novo.
    await fails(value(a.admin, 'SELECT app.generate_sample_count($1) AS r', [scheduleId]), 'FA575');
  });

  it('o Suri Equipe recebe a lista sem o saldo, só de quem foi escolhido', async () => {
    const { counts } = await mine();
    expect(counts).toHaveLength(1);
    expect(counts[0]).toMatchObject({ id: countId, name: 'Contagem da semana', dueOn: today });
    expect(counts[0].items).toHaveLength(7);
    const first = counts[0].items.find((i) => String(i.code) === String(p.s1.code));
    expect(first).toEqual({ id: item('s1').id, code: first.code, name: 'Shampoo 1', countedQuantity: null, barcodes: [p.s1.barcode] });
    expect(JSON.stringify(counts)).not.toMatch(/systemQuantity|system_quantity/);
    expect((await mine(a.admin)).counts).toEqual([]);
  });

  it('conta: só quem foi escolhido, quantidade válida, guarda o saldo da hora', async () => {
    await fails(setItem(item('s1').id, 5, a.admin), 'FA006');
    await fails(setItem(item('s1').id, -1), 'FA577');
    await fails(setItem(item('s1').id, 1.2345), 'FA577');
    await fails(setItem(item('s1').id, null), 'FA577');
    expect(await setItem(item('s1').id, 5)).toEqual({ pending: 6, done: false });
    expect(await setItem(item('s2').id, 3)).toEqual({ pending: 5, done: false });
    // Corrige antes da conferência: o saldo guardado é o da hora da última contagem.
    await move(p.s2.id, 1);
    expect(await setItem(item('s2').id, 4)).toEqual({ pending: 5, done: false });
    await setItem(item('s3').id, 5);
    await setItem(item('canceled').id, 0);
    await setItem(item('returned').id, 3);
    await setItem(item('accepted').id, 2);
    expect(await setItem(item('cost').id, 2)).toEqual({ pending: 0, done: true });
    expect((await mine()).counts).toEqual([]);

    const view = await detail(countId);
    items = view.items;
    expect(view.status).toBe('counted');
    expect(item('s2')).toMatchObject({ systemQuantity: 6, countedQuantity: 4, difference: -2, resolution: null });
    expect(item('s1')).toMatchObject({ systemQuantity: 5, countedQuantity: 5, difference: 0 });
    // As diferenças vêm primeiro.
    expect(items.slice(0, 3).every((i) => i.difference !== 0)).toBe(true);
    const [listed] = await value(a.admin, 'SELECT app.sample_counts() AS r');
    expect(listed).toMatchObject({ id: countId, status: 'counted', items: 7, counted: 7, matched: 4, pendingReview: 3 });
  });

  it('resolve as diferenças: ajusta o estoque ao contado ou mantém o saldo', async () => {
    await fails(resolve(countId, [item('s2').id], 'adjust', counter), 'FA002');
    await fails(resolve(countId, [item('s2').id], 'apagar'), 'FA005');
    await fails(resolve(countId, [item('s1').id], 'adjust'), 'FA578');
    await fails(resolve(countId, [item('s2').id, a.branch1.id], 'adjust'), 'FA004');
    expect(await balance(p.s2.id)).toBe(6);
    await fails(value(a.admin, 'SELECT app.close_sample_count($1) AS r', [countId]), 'FA580');

    // Quem só agenda mantém o saldo, mas não ajusta; o Gerente ajusta pela contagem (stock.sample_adjust)
    // sem ter o ajuste manual de estoque (stock.adjust).
    const [{ id: roleId }] = await own("INSERT INTO role (economic_group_id, name) VALUES ($1, 'Agenda') RETURNING id", [a.group.id]);
    await own("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'stock.sample_schedule'", [roleId]);
    const person = async (name, role) => {
      const [user] = await own('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name]);
      await own('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [user.id, role]);
      await own('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
      return user;
    };
    const scheduler = await person('Só agenda', roleId);
    const manager = await person('Gerente da loja', a.managerRole.id);
    await fails(resolve(countId, [item('s2').id], 'adjust', scheduler), 'FA002');
    expect((await detail(countId, scheduler)).canAdjust).toBe(false);
    expect((await detail(countId, manager)).canAdjust).toBe(true);
    expect((await own("SELECT app.user_has_permission($1, 'stock.adjust', $2) AS r", [manager.id, a.branch1.id]))[0].r).toBe(false);
    expect(await resolve(countId, [item('s2').id, item('returned').id], 'adjust', manager)).toBe(2);
    expect(await balance(p.s2.id)).toBe(4);
    expect(await balance(p.returned.id)).toBe(3);
    const [movement] = await own(
      `SELECT m.movement_type, m.quantity, m.reason FROM sample_count_item i JOIN stock_movement m ON m.id = i.movement_id WHERE i.id = $1`, [item('s2').id]);
    expect(movement).toMatchObject({ movement_type: 'inventory', quantity: '-2.000' });
    expect(movement.reason).toMatch(/^Contagem por amostra de \d{2}\/\d{2}\/\d{4}$/);
    await fails(resolve(countId, [item('s2').id], 'keep'), 'FA578');

    expect(await resolve(countId, [item('canceled').id], 'keep')).toBe(1);
    expect(await balance(p.canceled.id)).toBe(2);
    items = (await detail(countId)).items;
    expect(item('s2')).toMatchObject({ resolution: 'adjusted', resolvedByName: 'Gerente da loja' });
    expect(item('canceled')).toMatchObject({ resolution: 'kept' });

    await value(a.admin, 'SELECT app.close_sample_count($1) AS r', [countId]);
    expect(await detail(countId)).toMatchObject({ status: 'closed', closedByName: a.admin.name });
    await fails(setItem(item('s1').id, 9), 'FA576');
    await fails(resolve(countId, [item('s1').id], 'keep'), 'FA576');
  });

  it('produto controlado por lote não é ajustado pela contagem', async () => {
    await own('UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2', [p.lot.id, a.branch1.id]);
    const needsBatch = (await own('SELECT app.batch_required($1, $2) AS r', [p.lot.id, a.branch1.id]))[0].r;
    expect(needsBatch).toBe(true);
    // Entra pela devolução de uma venda.
    const sold = await sale(p.lot.id, 1);
    const [{ id: returnId }] = await own(
      `INSERT INTO sale_return (economic_group_id, branch_id, terminal_id, cash_session_id, sale_id, number, code, operator_id, reason, destination, returned_at, total)
       VALUES ($1, $2, $3, $4, $5, 900002, 'D1-900002', $6, 'Troca', 'cash', now(), 10) RETURNING id`,
      [a.group.id, a.branch1.id, a.terminal1.id, session, sold.id, a.admin.id]);
    await own('INSERT INTO sale_return_item (economic_group_id, sale_return_id, sale_item_id, quantity, amount) VALUES ($1, $2, $3, 1, 10)',
      [a.group.id, returnId, sold.itemId]);
    const id = await save(a.admin, schedule({ name: 'Devoluções', frequency: 'once', rules: { returns: true, periodDays: 1 } }));
    // Abrir a lista no app gera a contagem do dia; a única não repete.
    const { counts } = await mine();
    expect(counts.map((c) => c.name)).toEqual(['Devoluções']);
    const [listed] = (await value(a.admin, 'SELECT app.sample_count_schedules() AS r')).filter((s) => s.id === id);
    expect(listed).toMatchObject({ active: false, nextRunOn: null });
    expect((await mine()).counts).toHaveLength(1);

    const lot = counts[0].items.find((i) => String(i.code) === String(p.lot.code));
    for (const each of counts[0].items) await setItem(each.id, each.id === lot.id ? 1 : 3);
    const view = await detail(counts[0].id);
    expect(view.items.find((i) => i.id === lot.id)).toMatchObject({ byBatch: true, difference: 1 });
    await fails(resolve(counts[0].id, [lot.id], 'adjust'), 'FA579');
    expect(await resolve(counts[0].id, [lot.id], 'keep')).toBe(1);
  });

  it('a contagem agendada nasce no dia e a próxima data anda', async () => {
    const id = await save(a.admin, schedule({ name: 'Diária', frequency: 'daily', rules: { subcategories: [{ categoryId: sub, quantity: 1 }] } }));
    const before = (await value(a.admin, 'SELECT app.sample_counts() AS r')).filter((c) => c.name === 'Diária');
    expect(before).toHaveLength(1);
    expect(before[0]).toMatchObject({ status: 'open', items: 1, counted: 0, dueOn: today });
    const [listed] = (await value(a.admin, 'SELECT app.sample_count_schedules() AS r')).filter((s) => s.id === id);
    expect(listed.active).toBe(true);
    expect(listed.nextRunOn).toBe((await own('SELECT (app.local_today() + 1)::text AS d'))[0].d);
    // Abrir de novo não duplica.
    expect((await value(a.admin, 'SELECT app.sample_counts() AS r')).filter((c) => c.name === 'Diária')).toHaveLength(1);

    // Desligado não gera (a data fica parada); alterar religa e a data volta a andar.
    await fails(value(a.oneBranchUser, 'SELECT app.set_sample_count_schedule_active($1, false) AS r', [id]), 'FA002');
    await value(a.admin, 'SELECT app.set_sample_count_schedule_active($1, false) AS r', [id]);
    await own('UPDATE sample_count_schedule SET next_run_on = app.local_today() WHERE id = $1', [id]);
    await value(a.admin, 'SELECT app.sample_counts() AS r');
    const stopped = (await value(a.admin, 'SELECT app.sample_count_schedules() AS r')).find((s) => s.id === id);
    expect(stopped).toMatchObject({ active: false, nextRunOn: today });
    await save(a.admin, schedule({ name: 'Diária', frequency: 'daily', rules: { subcategories: [{ categoryId: sub, quantity: 1 }] } }), id);
    expect((await value(a.admin, 'SELECT app.sample_counts() AS r')).filter((c) => c.name === 'Diária')).toHaveLength(1);
    const again = (await value(a.admin, 'SELECT app.sample_count_schedules() AS r')).find((s) => s.id === id);
    expect(again.active).toBe(true);
    expect(again.nextRunOn).not.toBe(today);
  });

  it('calcula a próxima data pela repetição', async () => {
    const next = async (frequency, from) => (await own('SELECT app.sample_count_next_run($1, (app.local_today() + $2::int))::text AS d, app.local_today()::text AS t', [frequency, from]))[0];
    const plus = async (days) => (await own('SELECT (app.local_today() + $1::int)::text AS d', [days]))[0].d;
    expect((await next('daily', 0)).d).toBe(await plus(1));
    expect((await next('weekly', 0)).d).toBe(await plus(7));
    // Contagem atrasada 10 dias: a semanal segue no mesmo dia da semana, no futuro.
    expect((await next('weekly', -10)).d).toBe(await plus(4));
    expect((await next('once', 0)).d).toBeNull();
    const monthly = (await own("SELECT app.sample_count_next_run('monthly', app.local_today())::text AS d, (app.local_today() + interval '1 month')::date::text AS e"))[0];
    expect(monthly.d).toBe(monthly.e);
  });

  it('acuracidade por filial e por categoria; outro grupo não vê nada', async () => {
    const accuracy = await value(a.admin, 'SELECT app.sample_count_accuracy(NULL, NULL, NULL) AS r');
    expect(accuracy.counted).toBeGreaterThanOrEqual(7);
    expect(accuracy.matched).toBeLessThan(accuracy.counted);
    expect(accuracy.branches.map((x) => x.name)).toEqual([a.branch1.name]);
    const shampoo = accuracy.categories.find((c) => c.name === 'Shampoo');
    expect(shampoo).toMatchObject({ counted: 3, matched: 2 });
    expect(await value(b.admin, 'SELECT app.sample_count_accuracy(NULL, NULL, NULL) AS r')).toMatchObject({ counted: 0, matched: 0, branches: [] });
    expect(await value(b.admin, 'SELECT app.sample_counts() AS r')).toEqual([]);
    await fails(detail(countId, b.admin), 'FA006');
    await fails(detail(countId, a.oneBranchUser), 'FA002');
    // Direto na tabela, só as filiais permitidas.
    expect(await run(b.admin, 'SELECT id FROM v_sample_count')).toEqual([]);
    expect((await run(a.admin, 'SELECT id FROM v_sample_count_item WHERE count_id = $1', [countId])).length).toBe(7);
  });
});
