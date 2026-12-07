import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Calculadora de estoque, fase 2: média mensal sem as vendas atípicas e sem os dias sem estoque.

let a;
let b;
let session;
let clockMs = Date.now();
let sequence = 0;
let saleNumber = 800000 + randomInt(9000);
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
  "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at) VALUES ($1, $2, $3, 'adjustment', $4, 'teste da média', $5)",
  [a.group.id, a.branch1.id, product, quantity, daysAgo(days)]);
const OPEN = { sunday: 'full', monday: 'full', tuesday: 'full', wednesday: 'full', thursday: 'full', friday: 'full', saturday: 'full', holiday: 'full' };
let BASE;
const simulate = async (data = BASE, search = null, onlyAffected = false, user = a.admin, branch = a.branch1.id) =>
  (await asUser(user, 'SELECT app.product_average_simulate($1, $2::jsonb, $3, $4) AS r', [branch, JSON.stringify(data), search, onlyAffected]))[0].r;
const detail = async (product, data = BASE, user = a.admin) =>
  (await asUser(user, 'SELECT app.product_average_detail($1, $2, $3::jsonb) AS r', [a.branch1.id, product, JSON.stringify(data)]))[0].r;
const row = (result, product) => result.products.find((item) => item.id === product);

let pBig;
let pFew;
let pOne;
let pReturned;
let pImported;
let pStock;
let pNeverIn;
let pEmpty;
let bigSale;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT app.local_today()::text AS d")).rows[0].d;
  BASE = { periodDays: 30, endOn: dayOf(1), calendar: OPEN };
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: a.admin.id, opened_at: daysAgo(60).toISOString(), opening_float: 0 }]]);
  [pBig, pFew, pOne, pReturned, pImported, pStock, pNeverIn, pEmpty] = await Promise.all(
    ['Negociado', 'Poucas vendas', 'Unitário', 'Devolvido', 'Importado', 'Com falta', 'Sem entrada', 'Zerado'].map((name) => newProduct(name)));
  // O exemplo do pedido: vende de 2 a 5 por venda e, numa negociação, saíram 10.000 de uma vez.
  for (const [index, quantity] of [2, 3, 4, 5, 2, 3, 4, 5, 3, 4].entries()) await sell(pBig, quantity, 2 + index * 2);
  bigSale = await sell(pBig, 10000, 12);
  // Poucas vendas no período: não dá para conhecer o padrão.
  for (const [index, quantity] of [1, 1, 500].entries()) await sell(pFew, quantity, 3 + index);
  // Vende de um em um; uma venda de 8 fica abaixo do piso de 10.
  for (let index = 0; index < 6; index += 1) await sell(pOne, 1, 2 + index);
  await sell(pOne, 8, 9);
  // Venda grande com devolução de parte dela dentro do período.
  for (let index = 0; index < 5; index += 1) await sell(pReturned, 2, 2 + index);
  const returned = await sell(pReturned, 1000, 10);
  const returnId = (await ownerPool.query(
    `INSERT INTO sale_return (economic_group_id, branch_id, terminal_id, cash_session_id, sale_id, number, code, operator_id, reason, destination, returned_at, total)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'Teste', 'credit', $9, 4000) RETURNING id`,
    [a.group.id, a.branch1.id, a.terminal1.id, session, returned.id, returned.number, `D1-${String(returned.number).padStart(6, '0')}`, a.admin.id, daysAgo(8)],
  )).rows[0].id;
  await ownerPool.query('INSERT INTO sale_return_item (economic_group_id, sale_return_id, sale_item_id, quantity, amount) VALUES ($1, $2, $3, 400, 4000)', [a.group.id, returnId, returned.item]);
  // Vendas importadas do sistema anterior também entram no padrão.
  const job = (await ownerPool.query(
    "INSERT INTO document_import (economic_group_id, file_name, size_bytes, received_bytes, status, created_by) VALUES ($1, 'media.zip', 1, 1, 'done', $2) RETURNING id",
    [a.group.id, a.admin.id],
  )).rows[0].id;
  for (const [index, quantity] of [1, 1, 2, 1, 2, 300].entries()) {
    const sale = (await ownerPool.query(
      `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml)
       VALUES ($1, $2, $3, $4, '65', 1, $5, $6, 80, 0, 80, 0, $7) RETURNING id`,
      [a.group.id, a.branch1.id, job, String(randomInt(1e9)).padStart(44, '7'), 1 + randomInt(1e6), daysAgo(3 + index), `<nfeProc>${'<x/>'.repeat(40)}</nfeProc>`],
    )).rows[0].id;
    await ownerPool.query(
      'INSERT INTO imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total) VALUES ($1, $2, 1, $3, $4, 10, 0, 80)',
      [a.group.id, sale, pImported, quantity],
    );
  }
  // Com falta: entram 10 (25 dias atrás), vendem os 10 (20 dias), ficam zerados até entrarem 5 (10 dias); vendem 2 (5 dias).
  await receive(pStock, 10, 25);
  await sell(pStock, 10, 20);
  await receive(pStock, 5, 10);
  await sell(pStock, 2, 5);
  // Nunca teve entrada: o Suri não conhece o estoque, então não há dia zerado.
  await sell(pNeverIn, 3, 4);
  // Entraram 4, venderam os 4 e nunca mais chegou.
  await receive(pEmpty, 4, 28);
  await sell(pEmpty, 4, 27);
});
afterAll(closePools);

describe('vendas atípicas', () => {
  it('o exemplo do pedido: a venda de 10.000 sai da média; as de 2 a 5 ficam', async () => {
    const result = await simulate();
    expect(result).toMatchObject({ periodDays: 30, periodTo: dayOf(1), periodFrom: dayOf(30), workingDays: 30, cut: { sensitivity: 3, floor: 10, minSales: 5 } });
    // Padrão (75% das vendas até): 4,5; limite: 4,5 × 3 = 13,5.
    expect(row(result, pBig)).toMatchObject({
      quantity: 10035, salesCount: 11, typical: 4.5, limit: 13.5, atypicalSales: 1, atypicalQuantity: 10000,
      averageToday: 10035, averageClean: 35, averageAvailable: 35, zeroDays: 0,
    });
    expect(result.withAtypical).toBeGreaterThanOrEqual(3);
    const cut = await detail(pBig);
    expect(cut.sales).toHaveLength(1);
    expect(cut.sales[0]).toMatchObject({ quantity: 10000, origin: 'pdv', number: bigSale.number, returned: 0 });
    expect(cut.zeroRanges).toEqual([]);
  });

  it('poucas vendas no período: sem corte; o piso protege quem vende de um em um', async () => {
    const result = await simulate();
    expect(row(result, pFew)).toMatchObject({ quantity: 502, salesCount: 3, atypicalSales: 0, averageToday: 502, averageClean: 502 });
    expect(row(result, pOne)).toMatchObject({ quantity: 14, typical: 1, limit: 10, atypicalSales: 0, averageClean: 14 });
    // Piso menor: a venda de 8 passa do limite (5).
    const low = await simulate({ ...BASE, floor: 5 });
    expect(row(low, pOne)).toMatchObject({ limit: 5, atypicalSales: 1, atypicalQuantity: 8, averageClean: 6 });
    // Sensibilidade maior sobe o limite: 4,5 × 50 = 225; a de 10.000 continua fora.
    const loose = await simulate({ ...BASE, sensitivity: 50 });
    expect(row(loose, pBig)).toMatchObject({ limit: 225, atypicalSales: 1 });
    // Exigir mais vendas no período tira o corte de quem tem 11.
    const strict = await simulate({ ...BASE, minSales: 12 });
    expect(row(strict, pBig)).toMatchObject({ atypicalSales: 0, averageClean: 10035 });
  });

  it('a devolução da venda atípica sai junto; venda importada também é cortada', async () => {
    const result = await simulate();
    // 10 das vendas normais + 1.000 - 400 devolvidas = 610; sem a atípica (600 líquidas) ficam 10.
    expect(row(result, pReturned)).toMatchObject({ quantity: 610, atypicalSales: 1, atypicalQuantity: 600, averageToday: 610, averageClean: 10 });
    expect((await detail(pReturned)).sales[0]).toMatchObject({ quantity: 1000, returned: 400 });
    expect(row(result, pImported)).toMatchObject({ quantity: 307, atypicalSales: 1, atypicalQuantity: 300, averageClean: 7 });
    expect((await detail(pImported)).sales[0]).toMatchObject({ quantity: 300, origin: 'imported' });
  });
});

describe('dias sem estoque', () => {
  it('os dias zerados e sem movimentação saem dos dias úteis; antes da primeira entrada não contam', async () => {
    const result = await simulate();
    // Zerado do dia seguinte à venda dos 10 (19 dias atrás) até a véspera da entrada (11 dias atrás): 9 dias.
    expect(row(result, pStock)).toMatchObject({ quantity: 12, zeroDays: 9, zeroCalendarDays: 9, averageToday: 12, averageClean: 12 });
    expect(row(result, pStock).averageAvailable).toBeCloseTo(12 / 21 * 30, 4);
    expect((await detail(pStock)).zeroRanges).toEqual([{ from: dayOf(19), to: dayOf(11), workingDays: 9 }]);
    expect(row(result, pNeverIn)).toMatchObject({ zeroDays: 0, averageAvailable: 3 });
    // Zerado desde o dia seguinte à venda (26 dias atrás) até o fim do período: 26 dias; sobram 4 úteis.
    expect(row(result, pEmpty)).toMatchObject({ quantity: 4, zeroDays: 26, averageToday: 4, averageAvailable: 30 });
    expect((await detail(pEmpty)).zeroRanges).toEqual([{ from: dayOf(26), to: dayOf(1), workingDays: 26 }]);
    expect(result.withZeroDays).toBeGreaterThanOrEqual(2);
  });

  it('dia fechado no expediente não conta como dia útil perdido', async () => {
    const result = await simulate({ ...BASE, calendar: { ...OPEN, sunday: 'closed', saturday: 'half' } });
    const product = row(result, pStock);
    expect(product.zeroCalendarDays).toBe(9);
    expect(product.zeroDays).toBeLessThan(9);
    expect(product.averageAvailable).toBeCloseTo(12 / (result.workingDays - product.zeroDays) * 30, 4);
    const ranges = (await detail(pStock, { ...BASE, calendar: { ...OPEN, sunday: 'closed', saturday: 'half' } })).zeroRanges;
    expect(ranges[0].workingDays).toBe(product.zeroDays);
  });

  it('o período menor só enxerga o que está dentro dele', async () => {
    const result = await simulate({ ...BASE, periodDays: 8 });
    // De 8 dias atrás a ontem: só a venda de 2 (5 dias atrás); o estoque estava positivo.
    expect(row(result, pStock)).toMatchObject({ quantity: 2, zeroDays: 0 });
    expect(row(result, pEmpty)).toBeUndefined();
  });
});

describe('lista, filtros e permissões', () => {
  it('"só os afetados" e a busca filtram a lista, não os totais', async () => {
    const all = await simulate();
    expect(all.listed).toBe(all.total);
    const affected = await simulate(BASE, null, true);
    expect(affected.total).toBe(all.total);
    expect(affected.products.every((item) => item.atypicalSales > 0 || item.zeroDays > 0)).toBe(true);
    expect(affected.products.map((item) => item.id)).toEqual(expect.arrayContaining([pBig, pReturned, pImported, pStock, pEmpty]));
    expect(row(affected, pFew)).toBeUndefined();
    const name = (await ownerPool.query('SELECT display_name FROM product WHERE id = $1', [pStock])).rows[0].display_name;
    expect((await simulate(BASE, name)).products.map((item) => item.id)).toEqual([pStock]);
    const averages = all.products.map((item) => item.averageToday);
    expect(averages).toEqual([...averages].sort((x, y) => y - x));
  });

  it('parâmetros inválidos e quem não pode', async () => {
    for (const data of [{ ...BASE, sensitivity: 1 }, { ...BASE, sensitivity: 51 }, { ...BASE, sensitivity: '3' }, { ...BASE, floor: 0 }, { ...BASE, floor: 2.5 }, { ...BASE, minSales: 2 }, { ...BASE, minSales: 101 }]) {
      await expect(simulate(data)).rejects.toSatisfy(hasCode('FA253'));
      await expect(detail(pBig, data)).rejects.toSatisfy(hasCode('FA253'));
    }
    await expect(simulate({ ...BASE, periodDays: 5 })).rejects.toSatisfy(hasCode('FA584'));
    await expect(simulate({ ...BASE, endOn: today })).rejects.toSatisfy(hasCode('FA584'));
    await expect(simulate(BASE, null, false, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(simulate(BASE, null, false, b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(detail(pBig, BASE, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(detail(pBig, BASE, b.admin)).rejects.toSatisfy(hasCode('FA002'));
  });
});
