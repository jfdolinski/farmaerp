import { randomBytes, randomInt } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setTerminal, setUser } from './helpers.mjs';

// Margem mínima da venda: parâmetro por filial (desligado por padrão), conta pura conferida pelos
// casos compartilhados com o PDV, e o registro (com liberação e alerta) na chegada da venda.

const cases = JSON.parse(readFileSync(new URL('../../packages/margin-cases/cases.json', import.meta.url), 'utf8'));

let a;
let b;
let operator;
let manager;
let session;
let withCost;
let withoutCost;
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
async function as(user, sql, params = []) {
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
let sequence = 0;
async function push(entries, terminal = a.terminal1) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    const items = entries.map(([kind, payload]) => {
      sequence += 1;
      return { id: uuidV7(), sequence, kind, payload };
    });
    const { rows } = await client.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(items)]);
    await client.query('COMMIT');
    return rows[0].r.results;
  } finally {
    client.release();
  }
}
const setMargin = (user, percent, release = true, branch = a.branch1) =>
  as(user, 'SELECT app.set_branch_min_margin($1, $2, $3)', [branch.id, percent, release]);

let saleNumber = 0;
/** Venda em dinheiro; lines: [produto, total da linha]. */
function sale(lines, release = undefined) {
  saleNumber += 1;
  const total = Math.round(lines.reduce((sum, [, value]) => sum + value, 0) * 100) / 100;
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: lines.map(([product, value], i) => ({
      id: uuidV7(), line: i + 1, product_id: product, barcode_id: null, quantity: 1, unit_price: value, discount: 0, total: value, batch_id: null,
    })),
    payments: [{ id: uuidV7(), method: 'cash', amount: total }], subtotal: total, discount_total: 0, total,
    ...(release === undefined ? {} : { margin_release: release }),
  };
}
async function sell(lines, release) {
  const payload = sale(lines, release);
  expect((await push([['sale', payload]]))[0].status).toBe('applied');
  return payload.id;
}
const marginOf = async (saleId) => (await ownerPool.query(
  'SELECT revenue::float AS revenue, cost::float AS cost, margin_percent::float AS margin, min_percent::float AS min, below, released_by FROM sale_margin WHERE sale_id = $1', [saleId],
)).rows[0];
const alertOf = async (saleId) => (await ownerPool.query("SELECT detail FROM sale_alert WHERE sale_id = $1 AND kind = 'margin_below'", [saleId])).rows[0]?.detail;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), a.branch1.id]);
    return user;
  };
  operator = await person(`Operador margem ${tag()}`, 'Operador de caixa');
  manager = await person(`Gerente margem ${tag()}`, 'Gerente');
  const product = async (name) => {
    let base = '';
    for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
    const check = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
    const barcode = `${base}${(10 - (check % 10)) % 10}`;
    const id = (await as(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode })]))[0].id;
    await as(a.admin, 'SELECT app.set_product_price($1, NULL, $2, NULL)', [id, 100]);
    await as(a.admin, 'SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
      productLookup: barcode, branchId: a.branch1.id, direction: 'in', quantity: 1000, reason: 'Teste da margem mínima',
    })]);
    return id;
  };
  withCost = await product('Produto com custo');
  withoutCost = await product('Produto sem custo');
  // Custo médio de R$ 70 na filial 1, preso a uma compra montada direto no banco.
  const cnpj = branchCnpj(randomRoot());
  const supplier = (await ownerPool.query(
    "INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, 'DISTRIBUIDORA TESTE SA') RETURNING id", [a.group.id, cnpj],
  )).rows[0].id;
  // Chave da nota modelo 55, com o dígito verificador (módulo 11).
  let key = '';
  for (let i = 0; i < 43; i += 1) key += i === 20 || i === 21 ? '5' : String(randomInt(10));
  let weight = 2;
  let sum = 0;
  for (let i = key.length - 1; i >= 0; i -= 1) {
    sum += Number(key[i]) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  key += String(11 - (sum % 11) >= 10 ? 0 : 11 - (sum % 11));
  const invoice = (await ownerPool.query(
    `INSERT INTO purchase_invoice (economic_group_id, branch_id, supplier_id, access_key, series, number, issued_at, operation_type,
       purpose, environment, protocol_number, authorized_at, emitter_cnpj, emitter_name, products_total, invoice_total, status)
     VALUES ($1, $2, $3, $4, 1, 1, now(), 1, 1, 1, '135260000000077', now(), $5, 'DISTRIBUIDORA TESTE SA', 1, 1, 'posted') RETURNING id`,
    [a.group.id, a.branch1.id, supplier, key, cnpj],
  )).rows[0].id;
  const invoiceItem = (await ownerPool.query(
    `INSERT INTO purchase_invoice_item (economic_group_id, branch_id, invoice_id, item_number, supplier_code, description, cfop, unit,
       quantity, unit_price, products_value, product_id, match_source)
     VALUES ($1, $2, $3, 1, 'M1', 'Item', '5102', 'UN', 1, 1, 1, $4, 'manual') RETURNING id`,
    [a.group.id, a.branch1.id, invoice, withCost],
  )).rows[0].id;
  await ownerPool.query(
    `INSERT INTO product_cost (economic_group_id, branch_id, product_id, average_cost, stock_before, entry_quantity, entry_cost, purchase_invoice_item_id)
     VALUES ($1, $2, $3, 70, 0, 1, 70, $4)`,
    [a.group.id, a.branch1.id, withCost, invoiceItem],
  );
  session = uuidV7();
  const opened = await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened[0].status).toBe('applied');
});
afterAll(closePools);

describe('conta da margem (casos compartilhados com o PDV)', () => {
  for (const c of cases.margin) {
    it(c.name, async () => {
      const { rows: [{ r }] } = await ownerPool.query('SELECT app.sale_margin($1::jsonb, $2) AS r', [JSON.stringify(c.items), c.min]);
      expect(r).toEqual(c.expected);
    });
  }
});

describe('parâmetro da filial', () => {
  it('nasce desligado; só quem administra a estrutura muda; faixa de 0,01% a 99,99%', async () => {
    const fiscal = async () => (await ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS f', [a.branch1.id, a.terminal1.id])).rows[0].f;
    expect(await fiscal()).toMatchObject({ min_margin_percent: null, min_margin_release: true });
    await expect(setMargin(manager, 20)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setMargin(b.admin, 20)).rejects.toSatisfy(hasCode('FA006'));
    for (const bad of [0, -1, 100, 12.345]) await expect(setMargin(a.admin, bad)).rejects.toSatisfy(hasCode('FA556'));
    await expect(setMargin(a.admin, 20, null)).rejects.toSatisfy(hasCode('FA556'));
    await expect(ownerPool.query('UPDATE branch SET min_margin_percent = 100 WHERE id = $1', [a.branch1.id]))
      .rejects.toMatchObject({ constraint: 'branch_min_margin_check' });

    // Ligar marca a mudança para o caixa buscar de novo os dados da filial.
    await ownerPool.query("UPDATE sync_change SET deleted_at = now() WHERE entity = 'fiscal' AND branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
    await setMargin(a.admin, 25.5, false);
    expect((await ownerPool.query("SELECT count(*)::int AS n FROM sync_change WHERE entity = 'fiscal' AND branch_id = $1 AND deleted_at IS NULL", [a.branch1.id])).rows[0].n).toBe(1);
    expect(await fiscal()).toMatchObject({ min_margin_percent: 25.5, min_margin_release: false });
    expect((await as(a.admin, 'SELECT min_margin_percent::float AS p, min_margin_release AS r FROM v_branch WHERE id = $1', [a.branch1.id]))[0]).toEqual({ p: 25.5, r: false });
    await setMargin(a.admin, null, true);
    expect(await fiscal()).toMatchObject({ min_margin_percent: null, min_margin_release: true });
  });
});

describe('registro na chegada da venda', () => {
  it('desligada: a venda não guarda margem nem alerta', async () => {
    const id = await sell([[withCost, 50]]);
    expect(await marginOf(id)).toBeUndefined();
    expect(await alertOf(id)).toBeUndefined();
  });

  it('ligada: guarda a margem; no mínimo ou acima não tem alerta; item sem custo fica fora', async () => {
    await setMargin(a.admin, 30);
    const ok = await sell([[withCost, 100], [withoutCost, 40]]);
    expect(await marginOf(ok)).toEqual({ revenue: 100, cost: 70, margin: 30, min: 30, below: false, released_by: null });
    expect(await alertOf(ok)).toBeUndefined();
    // Liberação mandada sem precisar não fica registrada.
    const extra = await sell([[withCost, 120]], { supervisor_id: manager.id });
    expect(await marginOf(extra)).toMatchObject({ below: false, released_by: null });
    const noCost = await sell([[withoutCost, 10]]);
    expect(await marginOf(noCost)).toEqual({ revenue: 0, cost: 0, margin: null, min: 30, below: false, released_by: null });
  });

  it('abaixo do mínimo: vale com a liberação de quem pode; sem ela, a venda vale e fica o alerta', async () => {
    const released = await sell([[withCost, 90]], { supervisor_id: manager.id });
    expect(await marginOf(released)).toEqual({ revenue: 90, cost: 70, margin: 22.22, min: 30, below: true, released_by: manager.id });
    expect(await alertOf(released)).toBeUndefined();

    const check = async (release, problem) => {
      const id = await sell([[withCost, 90]], release);
      expect(await marginOf(id)).toMatchObject({ below: true, released_by: null });
      expect(await alertOf(id)).toEqual({ margin: 22.22, min: 30, problem });
    };
    await check(undefined, 'no_release');
    await check(null, 'no_release');
    await check('gerente', 'release_invalid');
    await check({ supervisor_id: 'x' }, 'release_invalid');
    await check({ supervisor_id: uuidV7() }, 'release_invalid');
    await check({ supervisor_id: b.admin.id }, 'release_invalid');
    await check({ supervisor_id: operator.id }, 'self_release');
    const clerk = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Sem permissão ${tag()}`])).rows[0];
    await check({ supervisor_id: clerk.id }, 'release_permission');
    // Filial que não aceita liberação: nem o gerente libera.
    await setMargin(a.admin, 30, false);
    await check({ supervisor_id: manager.id }, 'release_not_allowed');
    await setMargin(a.admin, 30, true);
  });

  it('reenvio da mesma venda não duplica; o registro não muda nem some', async () => {
    const payload = sale([[withCost, 80]]);
    expect((await push([['sale', payload]]))[0].status).toBe('applied');
    await push([['sale', payload]]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM sale_margin WHERE sale_id = $1', [payload.id])).rows[0].n).toBe(1);
    expect((await ownerPool.query("SELECT count(*)::int AS n FROM sale_alert WHERE sale_id = $1 AND kind = 'margin_below'", [payload.id])).rows[0].n).toBe(1);
    await expect(ownerPool.query('UPDATE sale_margin SET below = false WHERE sale_id = $1', [payload.id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(ownerPool.query('DELETE FROM sale_margin WHERE sale_id = $1', [payload.id])).rejects.toThrow();
  });

  it('margem e custo só aparecem para quem pode liberar na filial', async () => {
    const id = await sell([[withCost, 90]], { supervisor_id: manager.id });
    const detail = async (user) => (await as(user, 'SELECT app.sale_margin_detail($1) AS d', [id]))[0].d;
    const rows = async (user) => (await as(user, 'SELECT count(*)::int AS n FROM v_sale_margin WHERE sale_id = $1', [id]))[0].n;
    expect(await detail(manager)).toEqual({ revenue: 90, cost: 70, margin: 22.22, min: 30, below: true, releasedByName: manager.name });
    expect(await rows(manager)).toBe(1);
    expect(await detail(a.admin)).toMatchObject({ margin: 22.22 });
    for (const user of [operator, b.admin]) {
      expect(await detail(user)).toBeNull();
      expect(await rows(user)).toBe(0);
    }
    await setMargin(a.admin, null, true);
  });
});
