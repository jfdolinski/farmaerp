import { readFileSync } from 'node:fs';
import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, openTransactionsDone, ownerPool, setTerminal, setUser } from './helpers.mjs';

let a;
let b;
let operator;
let manager;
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
const iso = (offsetMs = 0) => new Date(Date.now() + offsetMs).toISOString();

async function committed(user, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const readAs = async (user, sql, params = []) => {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    return (await client.query(sql, params)).rows;
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
};
const asTerminal = async (sql, params = [], terminal = a.terminal1) => {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    return (await client.query(sql, params)).rows[0];
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
};
let sequence = 0;
async function push(entries, terminal = a.terminal1) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    const { rows } = await client.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(entries.map(([kind, payload]) => {
      sequence += 1;
      return { id: uuidV7(), sequence, kind, payload };
    }))]);
    await client.query('COMMIT');
    return rows[0].r.results;
  } finally {
    client.release();
  }
}
const codes = (results) => results.map((r) => [r.status, r.code]);
const person = async (roleName, groupFixture = a) => {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [groupFixture.group.id, `${roleName} ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, groupFixture.branch1.id]);
  const role = (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [groupFixture.group.id, roleName])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, groupFixture.branch1.id]);
  return user;
};

const cases = JSON.parse(readFileSync(new URL('../../packages/discount-cases/cases.json', import.meta.url), 'utf8'));

function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const total = digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0);
    const rest = (total * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}
const product = async () => {
  const sourceKey = `dev-${tag()}`;
  const catalogId = (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [JSON.stringify({
    sourceKey, name: `Produto ${sourceKey}`,
  })])).rows[0].id;
  return committed(a.admin, async (client) => {
    const { rows } = await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({
      displayName: `Produto ${sourceKey}`, barcode: gtin(), catalogProductId: catalogId,
    })]);
    await client.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id, barcode: (await client.query('SELECT code FROM product_barcode WHERE product_id = $1', [rows[0].id])).rows[0].code, code: (await client.query('SELECT code FROM product WHERE id = $1', [rows[0].id])).rows[0].code };
  });
};
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const rule = (actor, data) => committed(actor, (client) => client.query('SELECT app.create_discount_rule($1::jsonb) AS id', [JSON.stringify({
  name: 'Desconto de teste', kind: 'product', level: 'store_default', percent: 10, stacking: 'cumulative', ...data,
})]).then((r) => r.rows[0].id));
const saveGroup = (actor, id, name) => committed(actor, (client) => client.query('SELECT app.save_customer_group($1, $2) AS id', [id, name]).then((r) => r.rows[0].id));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  operator = await person('OPERADOR DE CAIXA');
  manager = await person('GERENTE');
});
afterAll(closePools);

describe('cálculo dos descontos (casos compartilhados com o PDV)', () => {
  const runs = [];
  for (const item of cases.cases) {
    const variants = item.variants ?? [{}];
    variants.forEach((variant, index) => runs.push({ name: `${item.name}${variants.length > 1 ? ` #${index + 1}` : ''}`, item, variant }));
  }
  it.each(runs)('$name', async ({ item, variant }) => {
    const rules = (variant.rules ?? item.rules).map((r) => ({ ...cases.base.rule, ...r }));
    const lines = (variant.lines ?? item.lines).map((l) => ({ ...l, product: cases.base.products[l.product] }));
    const context = { ...cases.base.context, ...(variant.context ?? {}) };
    const expected = variant.expected ?? item.expected;
    const result = (await ownerPool.query('SELECT app.discount_calculation($1::jsonb, $2::jsonb, $3::jsonb) AS r', [
      JSON.stringify(rules), JSON.stringify(lines), JSON.stringify(context),
    ])).rows[0].r;
    expect(result.map((r) => ({ line: r.line, total_cents: Number(r.total_cents), rules: r.applied.map((x) => x.rule_id) }))).toEqual(expected);
    for (const line of result) {
      expect(line.applied.reduce((sum, x) => sum + Number(x.amount_cents), 0)).toBe(Number(line.total_cents));
    }
  });
});

describe('regras de desconto', () => {
  it('cria cada tipo; campos fora do tipo, sem fim na promoção, cupom repetido ou fora do formato, faixa e nome: recusa', async () => {
    const group = await saveGroup(a.admin, null, `Idosos ${tag()}`);
    const kinds = [
      { kind: 'product', percent: 5 },
      { kind: 'promotion', percent: 15, validTo: '2099-01-01T00:00:00Z' },
      { kind: 'buy_x_pay_y', percent: null, buyQuantity: 3, payQuantity: 2 },
      { kind: 'quantity', percent: 50, minQuantity: 2 },
      { kind: 'payment_method', percent: 5, paymentMethod: 'pix' },
      { kind: 'customer_group', percent: 10, customerGroupId: group },
      { kind: 'birthday', percent: 15, stacking: 'exclusive' },
      { kind: 'cart_total', percent: 5, minTotal: 100 },
      { kind: 'coupon', percent: 10, coupon: ` cupom${tag().slice(0, 4)} ` },
    ];
    for (const data of kinds) {
      const id = await rule(a.admin, data);
      expect((await ownerPool.query('SELECT kind FROM discount_rule WHERE id = $1', [id])).rows[0].kind).toBe(data.kind);
    }
    const coupon = (await ownerPool.query("SELECT coupon FROM discount_rule WHERE kind = 'coupon' ORDER BY created_at DESC LIMIT 1")).rows[0].coupon;
    expect(coupon).toMatch(/^CUPOM[0-9A-F]{4}$/);
    await expect(rule(a.admin, { kind: 'coupon', coupon })).rejects.toSatisfy(hasCode('FA828'));
    await expect(rule(a.admin, { kind: 'coupon', coupon: 'com espaço' })).rejects.toSatisfy(hasCode('FA829'));
    await expect(rule(a.admin, { kind: 'product', percent: 5, minQuantity: 2 })).rejects.toSatisfy(hasCode('FA826'));
    await expect(rule(a.admin, { kind: 'buy_x_pay_y', buyQuantity: 3, payQuantity: 2 })).rejects.toSatisfy(hasCode('FA826'));
    await expect(rule(a.admin, { kind: 'customer_group', percent: 5 })).rejects.toSatisfy(hasCode('FA826'));
    await expect(rule(a.admin, { kind: 'promotion', percent: 5 })).rejects.toSatisfy(hasCode('FA827'));
    for (const bad of [{ percent: 0 }, { percent: 101 }, { kind: 'buy_x_pay_y', percent: null, buyQuantity: 2, payQuantity: 2 }, { kind: 'quantity', minQuantity: 1 }, { kind: 'cart_total', minTotal: 0 }]) {
      await expect(rule(a.admin, bad)).rejects.toSatisfy(hasCode('FA830'));
    }
    await expect(rule(a.admin, { name: ' ' })).rejects.toSatisfy(hasCode('FA831'));
    await expect(rule(a.admin, { kind: 'mágica' })).rejects.toSatisfy(hasCode('FA704'));
    await expect(rule(a.admin, { validFrom: '2026-01-02T00:00:00Z', validTo: '2026-01-01T00:00:00Z' })).rejects.toSatisfy(hasCode('FA703'));
    await expect(rule(a.admin, { level: 'manufacturer' })).rejects.toSatisfy(hasCode('FA702'));
    // Grupo de clientes, convênio e filial de outro grupo econômico.
    const outsiderGroup = await saveGroup(b.admin, null, `Fora ${tag()}`);
    await expect(rule(a.admin, { kind: 'customer_group', customerGroupId: outsiderGroup })).rejects.toSatisfy(hasCode('FA004'));
    await expect(rule(a.admin, { branchId: b.branch1.id })).rejects.toSatisfy(hasCode('FA002'));
    // Sem "Criar, editar e encerrar regras", não cria.
    await expect(rule(manager, {})).rejects.toSatisfy(hasCode('FA002'));
  });

  it('lista com a situação, encerra e não altera; quem não vê regras não vê', async () => {
    const active = await rule(a.admin, { name: `Ativa ${tag()}` });
    const scheduled = await rule(a.admin, { name: `Futura ${tag()}`, validFrom: '2099-01-01T00:00:00Z' });
    const ended = await rule(a.admin, { name: `Encerrada ${tag()}` });
    await committed(a.admin, (client) => client.query('SELECT app.end_discount_rule($1)', [ended]));
    await expect(committed(a.admin, (client) => client.query('SELECT app.end_discount_rule($1)', [ended]))).rejects.toSatisfy(hasCode('FA006'));
    await expect(committed(manager, (client) => client.query('SELECT app.end_discount_rule($1)', [active]))).rejects.toSatisfy(hasCode('FA002'));
    const current = await readAs(a.admin, 'SELECT * FROM app.list_discount_rules()');
    expect(current.find((r) => r.id === active)).toMatchObject({ status: 'active', target_name: null, stacking: 'cumulative' });
    expect(current.find((r) => r.id === scheduled)).toMatchObject({ status: 'scheduled' });
    expect(current.some((r) => r.id === ended)).toBe(false);
    const all = await readAs(a.admin, 'SELECT * FROM app.list_discount_rules(NULL, true)');
    expect(all.find((r) => r.id === ended)).toMatchObject({ status: 'ended' });
    expect(await readAs(operator, 'SELECT * FROM app.list_discount_rules()')).toEqual([]);
    expect(await readAs(b.admin, 'SELECT * FROM app.list_discount_rules(NULL, true)')).toEqual([]);
    await expect(ownerPool.query('UPDATE discount_rule SET percent = 50 WHERE id = $1', [active])).rejects.toSatisfy(hasCode('FA104'));
    await expect(ownerPool.query("UPDATE discount_rule SET valid_to = now() + interval '1 day' WHERE id = $1", [active])).rejects.toSatisfy(hasCode('FA104'));
  });
});

describe('grupos de clientes', () => {
  it('cria, renomeia, põe o cliente no grupo e não tira grupo em uso', async () => {
    const name = `Clínicas ${tag()}`;
    const group = await saveGroup(a.admin, null, name);
    await expect(saveGroup(a.admin, null, ` ${name.toLowerCase()} `)).rejects.toSatisfy(hasCode('FA215'));
    await expect(saveGroup(a.admin, null, '  ')).rejects.toSatisfy(hasCode('FA216'));
    await expect(saveGroup(operator, null, `Sem permissão ${tag()}`)).rejects.toSatisfy(hasCode('FA002'));
    await saveGroup(a.admin, group, `${name} renomeado`);
    await expect(saveGroup(b.admin, group, 'x')).rejects.toSatisfy(hasCode('FA006'));
    const customer = await committed(a.admin, (client) => client.query('SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({
      personType: 'individual', document: cpf(), name: 'Cliente Grupo',
    })]).then((r) => r.rows[0].id));
    await committed(a.admin, (client) => client.query('SELECT app.set_customer_group($1, $2)', [customer, group]));
    expect((await ownerPool.query('SELECT customer_group_id FROM customer WHERE id = $1', [customer])).rows[0].customer_group_id).toBe(group);
    await expect(committed(a.admin, (client) => client.query('SELECT app.remove_customer_group($1)', [group]))).rejects.toSatisfy(hasCode('FA105'));
    const other = await saveGroup(b.admin, null, `Outro ${tag()}`);
    await expect(committed(a.admin, (client) => client.query('SELECT app.set_customer_group($1, $2)', [customer, other]))).rejects.toSatisfy(hasCode('FA004'));
    await expect(committed(operator, (client) => client.query('SELECT app.set_customer_group($1, NULL)', [customer]))).rejects.toSatisfy(hasCode('FA002'));
    await committed(a.admin, (client) => client.query('SELECT app.set_customer_group($1, NULL)', [customer]));
    const inRule = await saveGroup(a.admin, null, `Com desconto ${tag()}`);
    await rule(a.admin, { kind: 'customer_group', customerGroupId: inRule });
    await expect(committed(a.admin, (client) => client.query('SELECT app.remove_customer_group($1)', [inRule]))).rejects.toSatisfy(hasCode('FA105'));
    await committed(a.admin, (client) => client.query('SELECT app.remove_customer_group($1)', [group]));
    expect((await readAs(a.admin, 'SELECT id FROM v_customer_group')).some((g) => g.id === group)).toBe(false);
  });
});

describe('desconto na venda com os cadastros da central', () => {
  it('produto, grupo do cliente, aniversariante e cupom pelo banco; simulador com permissão', async () => {
    // Só as regras deste caso: as dos outros testes saem.
    await ownerPool.query('UPDATE discount_rule SET deleted_at = now() WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id]);
    const item = await product();
    const group = await saveGroup(a.admin, null, `Funcionários ${tag()}`);
    const month = new Date().toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' }).slice(5, 7);
    const customer = await committed(a.admin, (client) => client.query('SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({
      personType: 'individual', document: cpf(), name: 'Cliente Desconto', birthDate: `1985-${month}-10`,
    })]).then((r) => r.rows[0].id));
    await committed(a.admin, (client) => client.query('SELECT app.set_customer_group($1, $2)', [customer, group]));
    const onProduct = await rule(a.admin, { level: 'product', productLookup: String(item.code), percent: 10, branchId: a.branch1.id });
    const onGroup = await rule(a.admin, { kind: 'customer_group', customerGroupId: group, percent: 5 });
    const birthday = await rule(a.admin, { kind: 'birthday', percent: 30, stacking: 'exclusive' });
    const code = `C${tag().toUpperCase()}`;
    const coupon = await rule(a.admin, { kind: 'coupon', coupon: code, percent: 2 });
    await rule(a.admin, { branchId: a.branch2.id, percent: 50 });
    const run = (context) => readAs(a.admin, 'SELECT app.simulate_discounts($1, $2::jsonb, $3::jsonb) AS r', [
      a.branch1.id, JSON.stringify([{ line: 1, product_id: item.id, quantity: 2, unit_price: 10 }]), JSON.stringify(context),
    ]).then((rows) => rows[0].r[0]);
    const plain = await run({});
    const ids = (r) => r.applied.map((x) => x.rule_id);
    expect(ids(plain)).toEqual([onProduct]);
    expect(Number(plain.total_cents)).toBe(200);
    // Aniversariante (exclusiva, 30%) passa da soma das acumuláveis (10 + 5 + 2).
    const party = await run({ customer_id: customer, coupon: code.toLowerCase() });
    expect([ids(party), Number(party.total_cents)]).toEqual([[birthday], 600]);
    const withoutBirthday = await ownerPool.query('UPDATE customer SET birth_date = NULL WHERE id = $1', [customer]);
    expect(withoutBirthday.rowCount).toBe(1);
    const grouped = await run({ customer_id: customer, coupon: code });
    expect(ids(grouped).sort()).toEqual([onProduct, onGroup, coupon].sort());
    expect(Number(grouped.total_cents)).toBe(340);
    await expect(readAs(operator, 'SELECT app.simulate_discounts($1, $2::jsonb, $3::jsonb)', [a.branch1.id, '[]', '{}'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(readAs(b.admin, 'SELECT app.simulate_discounts($1, $2::jsonb, $3::jsonb)', [a.branch1.id, '[]', '{}'])).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('descida para o PDV', () => {
  it('regras da filial e da rede descem; encerrada desce vazia; produto com a hierarquia e cliente com o grupo', async () => {
    const network = await rule(a.admin, { name: `Rede ${tag()}` });
    const here = await rule(a.admin, { name: `Filial ${tag()}`, branchId: a.branch1.id });
    const there = await rule(a.admin, { name: `Outra ${tag()}`, branchId: a.branch2.id });
    const initial = await ownerPool.query('SELECT id FROM app.pdv_targets($1, $2, $3, NULL, NULL) WHERE rank = 6', [a.branch1.id, a.group.id, a.terminal1.id]);
    const sent = initial.rows.map((r) => r.id);
    expect(sent).toEqual(expect.arrayContaining([network, here]));
    expect(sent).not.toContain(there);
    const data = (await ownerPool.query('SELECT * FROM app.pdv_discount_rule_data($1, $2::uuid[])', [a.branch1.id, [network, there]])).rows;
    expect(data.find((r) => r.id === network).data).toMatchObject({ id: network, kind: 'product', level: 'store_default', percent: 10, stacking: 'cumulative' });
    expect(data.find((r) => r.id === there).data).toBeNull();
    const mark = (await ownerPool.query('SELECT pg_current_xact_id()::text AS x')).rows[0].x;
    await committed(a.admin, (client) => client.query('SELECT app.end_discount_rule($1)', [network]));
    // A janela vai até a transação aberta mais antiga: espera as que já estavam abertas.
    await openTransactionsDone();
    const changed = await ownerPool.query('SELECT id FROM app.pdv_targets($1, $2, $3, $4::xid8, pg_snapshot_xmin(pg_current_snapshot())) WHERE rank = 6', [
      a.branch1.id, a.group.id, a.terminal1.id, mark,
    ]);
    expect(changed.rows.map((r) => r.id)).toContain(network);
    expect((await ownerPool.query('SELECT data FROM app.pdv_discount_rule_data($1, ARRAY[$2]::uuid[])', [a.branch1.id, network])).rows[0].data).toBeNull();
    const item = await product();
    const productData = (await ownerPool.query('SELECT data FROM app.pdv_product_data($1, ARRAY[$2]::uuid[])', [a.branch1.id, item.id])).rows[0].data;
    expect(productData.discount_subject).toMatchObject({ id: item.id });
    expect(Object.keys(productData.discount_subject).sort()).toEqual([
      'category_id', 'commission_group_id', 'department_id', 'id', 'manufacturer_id', 'price_family_id', 'pricing_group_id', 'subcategory_id',
    ]);
  });
});

describe('venda com desconto automático (conferência na central)', () => {
  let session;
  let saleNumber = 800000 + randomInt(9000);
  // Venda a R$ 10 por unidade; auto e manual por item, com as regras que o PDV aplicou.
  const sale = (lines, overrides = {}) => {
    saleNumber += 1;
    const items = lines.map((line, index) => {
      const auto = line.auto ?? 0;
      const discount = Math.round((auto + (line.manual ?? 0)) * 100) / 100;
      return {
        id: uuidV7(), line: index + 1, product_id: line.product.id, quantity: line.quantity, unit_price: 10, discount,
        auto_discount: auto, discount_rules: line.rules ?? (auto > 0 ? [] : null),
        total: Math.round((line.quantity * 10 - discount) * 100) / 100, ...(line.extra ?? {}),
      };
    });
    const subtotal = items.reduce((sum, i) => sum + i.quantity * 10, 0);
    const discount = Math.round(items.reduce((sum, i) => sum + i.discount, 0) * 100) / 100;
    const total = Math.round((subtotal - discount) * 100) / 100;
    return {
      id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: manager.id, customer_id: null, sold_at: iso(),
      fiscal_model: '65', items, payments: [{ id: uuidV7(), method: 'cash', amount: total }],
      subtotal, discount_total: discount, total, ...overrides,
    };
  };
  const alertsOf = async (saleId) => (await ownerPool.query(
    "SELECT kind, detail FROM sale_alert WHERE sale_id = $1 AND kind IN ('auto_discount', 'discount_above_rule', 'discount_above_limit') ORDER BY kind",
    [saleId],
  )).rows;

  beforeAll(async () => {
    session = uuidV7();
    await push([['cash_session_open', { id: session, operator_id: manager.id, opened_at: iso(), opening_float: 0 }]]);
  });

  it('o automático certo não alerta e guarda as regras; a mais vira alerta; regra encerrada depois ainda vale', async () => {
    await ownerPool.query('UPDATE discount_rule SET deleted_at = now() WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id]);
    const item = await product();
    const tenPercent = await rule(a.admin, { name: 'Produto 10%', level: 'product', productLookup: String(item.code), percent: 10 });
    const pix = await rule(a.admin, { name: 'PIX 5%', kind: 'payment_method', paymentMethod: 'pix', percent: 5, branchId: a.branch1.id });

    const right = sale([{ product: item, quantity: 2, auto: 2, rules: [{ rule_id: tenPercent, amount: 2 }] }]);
    expect(codes(await push([['sale', right]]))).toEqual([['applied', null]]);
    expect(await alertsOf(right.id)).toEqual([]);
    const stored = (await ownerPool.query('SELECT auto_discount::float, discount::float FROM sale_item WHERE id = $1', [right.items[0].id])).rows[0];
    expect(stored).toEqual({ auto_discount: 2, discount: 2 });
    await expect(ownerPool.query('UPDATE sale_item SET auto_discount = 0 WHERE id = $1', [right.items[0].id])).rejects.toSatisfy(hasCode('FA104'));
    const used = (await ownerPool.query('SELECT discount_rule_id, amount::float FROM sale_item_discount WHERE sale_item_id = $1', [right.items[0].id])).rows;
    expect(used).toEqual([{ discount_rule_id: tenPercent, amount: 2 }]);
    const detail = (await readAs(a.admin, 'SELECT app.sale_detail($1) AS d', [right.id]))[0].d;
    expect(detail.items[0]).toMatchObject({ auto_discount: 2, discount_rules: [{ rule_id: tenPercent, name: 'PRODUTO 10%', amount: 2 }] });

    // PIX 5% só com a venda toda em PIX: em dinheiro, o PDV não podia ter dado.
    const wrong = sale([{ product: item, quantity: 2, auto: 3, rules: [{ rule_id: tenPercent, amount: 2 }, { rule_id: pix, amount: 1 }] }]);
    expect(codes(await push([['sale', wrong]]))).toEqual([['applied', null]]);
    expect(await alertsOf(wrong.id)).toEqual([{ kind: 'auto_discount', detail: expect.objectContaining({ pdv_discount: 3, expected_discount: 2 }) }]);
    const paidPix = sale([{ product: item, quantity: 2, auto: 3, rules: [{ rule_id: tenPercent, amount: 2 }, { rule_id: pix, amount: 1 }] }]);
    paidPix.payments = [{ id: uuidV7(), method: 'pix', amount: paidPix.total }];
    await push([['sale', paidPix]]);
    expect(await alertsOf(paidPix.id)).toEqual([]);

    // Venda feita antes de a regra ser encerrada, recebida depois: confere com a regra.
    const soldBefore = new Date().toISOString();
    await committed(a.admin, (client) => client.query('SELECT app.end_discount_rule($1)', [tenPercent]));
    const late = sale([{ product: item, quantity: 1, auto: 1, rules: [{ rule_id: tenPercent, amount: 1 }] }], { sold_at: soldBefore });
    await push([['sale', late]]);
    expect(await alertsOf(late.id)).toEqual([]);
    const after = sale([{ product: item, quantity: 1, auto: 1, rules: [{ rule_id: tenPercent, amount: 1 }] }]);
    await push([['sale', after]]);
    expect((await alertsOf(after.id)).map((r) => r.kind)).toEqual(['auto_discount']);
  });

  it('os limites do manual valem só sobre a parte manual; cupom guardado em caixa alta', async () => {
    await ownerPool.query('UPDATE discount_rule SET deleted_at = now() WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id]);
    const item = await product();
    const big = await rule(a.admin, { name: 'Cupom 50%', kind: 'coupon', coupon: `C${tag().toUpperCase()}`, level: 'product', productLookup: String(item.code), percent: 50 });
    const code = (await ownerPool.query('SELECT coupon FROM discount_rule WHERE id = $1', [big])).rows[0].coupon;
    await committed(a.admin, (client) => client.query('SELECT app.create_product_rule($1::jsonb)', [JSON.stringify({
      typeCode: 'max_discount', level: 'product', productLookup: String(item.code), value: 5,
    })]));
    // 50% automático + 4% manual: o manual está dentro do máximo de 5% do produto.
    const fine = sale([{ product: item, quantity: 10, auto: 50, manual: 4, rules: [{ rule_id: big, amount: 50 }] }], { coupon: code.toLowerCase() });
    expect(codes(await push([['sale', fine]]))).toEqual([['applied', null]]);
    expect(await alertsOf(fine.id)).toEqual([]);
    expect((await ownerPool.query('SELECT coupon FROM sale WHERE id = $1', [fine.id])).rows[0].coupon).toBe(code);
    // Manual de 6% passa do máximo do produto (o gerente do teste não pode passar da regra).
    const above = sale([{ product: item, quantity: 10, auto: 50, manual: 6, rules: [{ rule_id: big, amount: 50 }] }], { coupon: code });
    await push([['sale', above]]);
    expect((await alertsOf(above.id)).map((r) => r.kind)).toContain('discount_above_rule');
    // Sem o cupom, os 50% não valiam.
    const noCoupon = sale([{ product: item, quantity: 10, auto: 50, rules: [{ rule_id: big, amount: 50 }] }]);
    await push([['sale', noCoupon]]);
    expect((await alertsOf(noCoupon.id)).map((r) => r.kind)).toEqual(['auto_discount']);
  });

  it('fora do formato: automático maior que o desconto, soma das regras errada, sem regras, regra de outro grupo, cupom longo', async () => {
    const item = await product();
    const ok = await rule(a.admin, { name: `Ok ${tag()}` });
    const outsider = await rule(b.admin, { name: `Fora ${tag()}` });
    const bad = [
      sale([{ product: item, quantity: 1, auto: 2, manual: 0, rules: [{ rule_id: ok, amount: 2 }], extra: { discount: 1, total: 9 } }]),
      sale([{ product: item, quantity: 1, auto: 1, rules: [{ rule_id: ok, amount: 0.5 }] }]),
      sale([{ product: item, quantity: 1, auto: 1, rules: null, extra: { discount_rules: null } }]),
      sale([{ product: item, quantity: 1, auto: 1, rules: [{ rule_id: 'nada', amount: 1 }] }]),
      sale([{ product: item, quantity: 1, auto: 1, rules: [{ rule_id: ok, amount: -1 }, { rule_id: ok, amount: 2 }] }]),
      sale([{ product: item, quantity: 1, auto: 0, extra: { auto_discount: 'x' } }]),
      sale([{ product: item, quantity: 1 }], { coupon: 'x'.repeat(41) }),
      sale([{ product: item, quantity: 1 }], { coupon: 12 }),
    ];
    expect(codes(await push(bad.map((s) => ['sale', s])))).toEqual(bad.map(() => ['conflict', 'FA962']));
    const foreign = sale([{ product: item, quantity: 1, auto: 1, rules: [{ rule_id: outsider, amount: 1 }] }]);
    expect(codes(await push([['sale', foreign]]))).toEqual([['conflict', 'FA004']]);
    // PDV antigo (sem os campos novos) continua aceito.
    const old = sale([{ product: item, quantity: 1, manual: 0 }]);
    delete old.items[0].auto_discount;
    delete old.items[0].discount_rules;
    expect(codes(await push([['sale', old]]))).toEqual([['applied', null]]);
  });
});

describe('importação de promoções por planilha', () => {
  // Dia de hoje e dias seguintes no horário de Brasília (aaaa-mm-dd, como a API envia).
  const day = (offset = 0) => new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10);
  const importAs = (actor, branchId, rows, apply) => committed(actor, (client) => client.query(
    'SELECT app.import_promotions($1, $2::jsonb, $3) AS r', [branchId, JSON.stringify(rows), apply],
  ).then((r) => r.rows[0].r));
  const promos = (productId) => ownerPool.query(
    'SELECT * FROM discount_rule WHERE product_id = $1 AND promo_price IS NOT NULL ORDER BY created_at, id', [productId],
  ).then((r) => r.rows);
  const discountOf = async (productId, quantity = 1, branchId = a.branch1.id) => {
    const result = (await ownerPool.query('SELECT app.auto_discounts($1, $2::jsonb, $3::jsonb) AS r', [
      branchId, JSON.stringify([{ line: 1, product_id: productId, quantity, unit_price: 10 }]), JSON.stringify({}),
    ])).rows[0].r;
    return Number(result[0].total_cents);
  };
  const appliedRules = async (productId, branchId = a.branch1.id) => (await ownerPool.query('SELECT app.auto_discounts($1, $2::jsonb, $3::jsonb) AS r', [
    branchId, JSON.stringify([{ line: 1, product_id: productId, quantity: 1, unit_price: 10 }]), JSON.stringify({}),
  ])).rows[0].r[0].applied.map((x) => x.rule_id);

  it('conferir não grava; importar cria a promoção exclusiva de preço fixo, do início do 1º dia ao fim do último', async () => {
    const item = await product();
    const row = { line: 2, barcode: item.barcode, name: 'Nome só para conferência', price: '7.50', start: day(0), end: day(10) };
    const preview = await importAs(a.admin, null, [row], false);
    expect(preview).toMatchObject({ applied: false, total: 1, created: 1, replaced: 0, unchanged: 0, failed: 0, errors: [], warnings: [] });
    expect(await promos(item.id)).toHaveLength(0);

    const applied = await importAs(a.admin, null, [row], true);
    expect(applied).toMatchObject({ applied: true, created: 1, failed: 0 });
    const [saved] = await promos(item.id);
    expect(saved).toMatchObject({ kind: 'promotion', level: 'product', branch_id: null, stacking: 'exclusive', percent: null });
    expect(Number(saved.promo_price)).toBe(7.5);
    expect(saved.name).toMatch(/^PROMOÇÃO PRODUTO /);
    const brt = (value) => new Date(new Date(value).getTime() - 3 * 3600_000).toISOString();
    expect(brt(saved.valid_from)).toBe(`${day(0)}T00:00:00.000Z`);
    expect(brt(saved.valid_to)).toBe(`${day(11)}T00:00:00.000Z`);
    // (10,00 − 7,50) × 2 = 5,00 de desconto.
    expect(await discountOf(item.id, 2)).toBe(500);
  });

  it('cada linha vale por si: código desconhecido, valor, datas e promoção terminada ficam de fora com o motivo', async () => {
    const good = await product();
    const other = await product();
    const rows = [
      { line: 2, barcode: '0000000000000', price: '5', start: day(0), end: day(5) },
      { line: 3, barcode: '', price: '5', start: day(0), end: day(5) },
      { line: 4, barcode: other.barcode, price: 'abc', start: day(0), end: day(5) },
      { line: 5, barcode: other.barcode, price: '0', start: day(0), end: day(5) },
      { line: 6, barcode: other.barcode, price: '5', start: day(0), end: '2026-13-01' },
      { line: 7, barcode: other.barcode, price: '5', start: '15/12/2026', end: day(5) },
      { line: 8, barcode: other.barcode, price: '5', start: day(5), end: day(1) },
      { line: 9, barcode: other.barcode, price: '5', start: day(-10), end: day(-1) },
      { line: 10, barcode: good.barcode, price: '6', start: day(0), end: day(5) },
    ];
    const result = await importAs(a.admin, a.branch1.id, rows, true);
    expect(result).toMatchObject({ total: 9, created: 1, failed: 8 });
    expect(result.errors.map((e) => [e.line, e.sqlstate, e.detail])).toEqual([
      [2, 'FA563', null], [3, 'FA563', null], [4, 'FA532', 'vlr_promocao'], [5, 'FA567', null],
      [6, 'FA564', 'data_final'], [7, 'FA564', 'data_inicio'], [8, 'FA565', null], [9, 'FA566', null],
    ]);
    expect(await promos(other.id)).toHaveLength(0);
    expect((await promos(good.id))[0].branch_id).toBe(a.branch1.id);
  });

  it('importar de novo: igual fica; preço novo no período substitui; outra abrangência é outra promoção', async () => {
    const item = await product();
    const row = { line: 2, barcode: item.barcode, price: '8', start: day(0), end: day(10) };
    await importAs(a.admin, null, [row], true);
    expect(await importAs(a.admin, null, [row], true)).toMatchObject({ created: 0, replaced: 0, unchanged: 1 });

    const replaced = await importAs(a.admin, null, [{ ...row, price: '6.5', start: day(2) }], true);
    expect(replaced).toMatchObject({ created: 0, replaced: 1, unchanged: 0 });
    const all = await promos(item.id);
    expect(all).toHaveLength(2);
    expect(all[0].deleted_at).not.toBeNull();
    expect(all[1].deleted_at).toBeNull();
    expect(Number(all[1].promo_price)).toBe(6.5);

    // Promoção só da filial não mexe na da rede: as duas ficam, e a de maior desconto vale.
    expect(await importAs(a.admin, a.branch1.id, [{ ...row, price: '9' }], true)).toMatchObject({ created: 1 });
    expect((await promos(item.id)).filter((r) => r.deleted_at === null)).toHaveLength(2);

    // Mesmo produto duas vezes na planilha, com períodos que se cruzam: vale a última linha.
    const twice = await importAs(a.admin, null, [{ ...row, price: '7' }, { ...row, line: 3, price: '5' }], true);
    expect(twice).toMatchObject({ replaced: 2, failed: 0 });
    const network = (await promos(item.id)).filter((r) => r.deleted_at === null && r.branch_id === null);
    expect(network.map((r) => Number(r.promo_price))).toEqual([5]);
  });

  it('valor da promoção igual ou acima do preço entra com o aviso de que não dá desconto hoje', async () => {
    const item = await product();
    const result = await importAs(a.admin, a.branch1.id, [
      { line: 2, barcode: item.barcode, price: '10', start: day(0), end: day(3) },
    ], true);
    expect(result).toMatchObject({ created: 1, warnings: [{ line: 2, barcode: item.barcode }] });
    const [saved] = await promos(item.id);
    expect(await appliedRules(item.id)).not.toContain(saved.id);
  });

  it('sem permissão de regras não importa; filial de outro grupo também não', async () => {
    const item = await product();
    const row = { line: 2, barcode: item.barcode, price: '5', start: day(0), end: day(3) };
    await expect(importAs(operator, a.branch1.id, [row], false)).rejects.toSatisfy(hasCode('FA002'));
    await expect(importAs(a.admin, b.branch1.id, [row], false)).rejects.toSatisfy(hasCode('FA002'));
    await expect(importAs(a.admin, null, [], false)).rejects.toSatisfy(hasCode('FA005'));
  });

  it('o preço da promoção não muda depois de gravado (a troca é por outra promoção)', async () => {
    const item = await product();
    await importAs(a.admin, null, [{ line: 2, barcode: item.barcode, price: '5', start: day(0), end: day(3) }], true);
    const [saved] = await promos(item.id);
    await expect(ownerPool.query('UPDATE discount_rule SET promo_price = 4 WHERE id = $1', [saved.id])).rejects.toThrow();
    await expect(ownerPool.query(
      "INSERT INTO discount_rule (economic_group_id, name, kind, level, promo_price, stacking, valid_to) VALUES ($1, 'x', 'product', 'store_default', 5, 'cumulative', now() + interval '1 day')",
      [a.group.id],
    )).rejects.toThrow(/discount_rule_fields_check/);
  });
});

describe('novo desconto em lote (retaguarda)', () => {
  const day = (offset = 0) => new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10);
  const lookup = (user, code) => readAs(user, 'SELECT app.discount_product($1) AS r', [code]).then((rows) => rows[0].r);
  const createAs = (actor, name, rows) => committed(actor, (client) => client.query(
    'SELECT app.create_discount_rules($1, $2::jsonb) AS r', [name, JSON.stringify(rows)],
  ).then((r) => r.rows[0].r));
  const rulesOf = (productId) => ownerPool.query(
    'SELECT * FROM discount_rule WHERE product_id = $1 AND deleted_at IS NULL ORDER BY created_at, id', [productId],
  ).then((r) => r.rows);

  it('acha o produto pelo código de barras ou pelo código, com o preço da rede; desconhecido volta vazio', async () => {
    const item = await product();
    expect(await lookup(a.admin, item.barcode)).toMatchObject({ id: item.id, barcode: item.barcode, price: 10 });
    expect(await lookup(a.admin, String(item.code))).toMatchObject({ id: item.id, code: Number(item.code) });
    expect(await lookup(a.admin, '0000000000000')).toBeNull();
    expect(await lookup(b.admin, item.barcode)).toBeNull();
  });

  it('grava uma promoção por produto: percentual ou preço promocional, combina, filial, período e motivo', async () => {
    const first = await product();
    const second = await product();
    const result = await createAs(a.admin, 'Promoção de dezembro', [
      { line: 1, targetId: first.id, percent: 15, stacking: 'exclusive', branchId: null, start: day(0), end: day(10), reason: '' },
      { line: 2, targetId: second.id, promoPrice: 7.5, stacking: 'cumulative', branchId: a.branch1.id, start: day(1), end: day(5), reason: 'Ponta de gôndola' },
    ]);
    expect(result).toEqual({ created: 2, errors: [] });
    const [one] = await rulesOf(first.id);
    expect(one).toMatchObject({ name: 'PROMOÇÃO DE DEZEMBRO', kind: 'promotion', level: 'product', branch_id: null, stacking: 'exclusive', promo_price: null, reason: null });
    expect(Number(one.percent)).toBe(15);
    const brt = (value) => new Date(new Date(value).getTime() - 3 * 3600_000).toISOString();
    expect(brt(one.valid_from)).toBe(`${day(0)}T00:00:00.000Z`);
    expect(brt(one.valid_to)).toBe(`${day(11)}T00:00:00.000Z`);
    const [two] = await rulesOf(second.id);
    expect(two).toMatchObject({ branch_id: a.branch1.id, stacking: 'cumulative', percent: null, reason: 'PONTA DE GÔNDOLA' });
    expect(Number(two.promo_price)).toBe(7.5);
  });

  it('tudo ou nada: com uma linha errada nada é gravado, e cada erro volta com a linha', async () => {
    const good = await product();
    const other = await product();
    const base = { stacking: 'exclusive', branchId: null, start: day(0), end: day(5) };
    const result = await createAs(a.admin, 'Promoção', [
      { ...base, line: 1, targetId: good.id, percent: 10 },
      { ...base, line: 2, targetId: uuidV7(), percent: 10 },
      { ...base, line: 3, targetId: other.id, percent: 10, promoPrice: 5 },
      { ...base, line: 4, targetId: other.id, percent: 10, start: day(5), end: day(1) },
      { ...base, line: 5, targetId: other.id, percent: 10, start: day(-10), end: day(-1) },
      { ...base, line: 6, targetId: other.id, percent: 150 },
    ]);
    expect(result.created).toBe(0);
    expect(result.errors.map((e) => [e.line, e.sqlstate])).toEqual([
      [2, 'FA563'], [3, 'FA005'], [4, 'FA565'], [5, 'FA566'], [6, '23514'],
    ]);
    expect(result.errors[4].constraint).toBe('discount_rule_percent_check');
    expect(await rulesOf(good.id)).toHaveLength(0);
  });

  it('sem permissão de regras na filial não grava; lista vazia é recusada', async () => {
    const item = await product();
    const row = { line: 1, targetId: item.id, percent: 10, stacking: 'exclusive', branchId: a.branch1.id, start: day(0), end: day(3) };
    expect((await createAs(operator, 'Promoção', [row])).errors.map((e) => e.sqlstate)).toEqual(['FA002']);
    expect((await createAs(a.admin, 'Promoção', [{ ...row, branchId: b.branch1.id }])).errors.map((e) => e.sqlstate)).toEqual(['FA002']);
    await expect(createAs(a.admin, 'Promoção', [])).rejects.toSatisfy(hasCode('FA005'));
    expect(await rulesOf(item.id)).toHaveLength(0);
  });

  it('todos os tipos no mesmo produto, cada um com os campos dele; só a promoção exige o fim', async () => {
    const item = await product();
    const mark = tag().toUpperCase();
    const groupId = (await ownerPool.query('INSERT INTO customer_group (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `GRUPO ${mark}`])).rows[0].id;
    const base = { level: 'product', targetId: item.id, stacking: 'exclusive', branchId: null, start: day(0), end: null };
    const result = await createAs(a.admin, 'Todos os tipos', [
      { ...base, line: 1, kind: 'product', percent: 5 },
      { ...base, line: 2, kind: 'buy_x_pay_y', buyQuantity: 3, payQuantity: 2 },
      { ...base, line: 3, kind: 'quantity', percent: 10, minQuantity: 2 },
      { ...base, line: 4, kind: 'payment_method', percent: 4, paymentMethod: 'pix' },
      { ...base, line: 5, kind: 'customer_group', percent: 6, customerGroupId: groupId },
      { ...base, line: 6, kind: 'birthday', percent: 7 },
      { ...base, line: 7, kind: 'cart_total', percent: 8, minTotal: 100 },
      { ...base, line: 8, kind: 'coupon', percent: 9, coupon: `c${mark}` },
      { ...base, line: 9, kind: 'promotion', percent: 11, end: day(3) },
    ]);
    expect(result).toEqual({ created: 9, errors: [] });
    const saved = Object.fromEntries((await rulesOf(item.id)).map((r) => [r.kind, r]));
    expect(saved.buy_x_pay_y).toMatchObject({ buy_quantity: 3, pay_quantity: 2, percent: null, valid_to: null });
    expect(saved.quantity).toMatchObject({ min_quantity: 2, valid_to: null });
    expect(saved.payment_method.payment_method).toBe('pix');
    expect(saved.customer_group.customer_group_id).toBe(groupId);
    expect(Number(saved.cart_total.min_total)).toBe(100);
    expect(saved.coupon.coupon).toBe(`C${mark}`);
    expect(saved.promotion.valid_to).not.toBeNull();
  });

  it('vale para os outros alvos; campo de outro tipo, alvo errado e promoção sem fim voltam na linha', async () => {
    const mark = tag().toUpperCase();
    const department = (await ownerPool.query('INSERT INTO product_category (economic_group_id, level, name) VALUES ($1, 1, $2) RETURNING id', [a.group.id, `DEPTO LOTE ${mark}`])).rows[0].id;
    const base = { kind: 'buy_x_pay_y', buyQuantity: 3, payQuantity: 2, stacking: 'exclusive', branchId: a.branch1.id, start: day(0), end: day(5) };
    expect(await createAs(a.admin, `Lote ${mark}`, [
      { ...base, line: 1, level: 'department', targetId: department },
      { ...base, line: 2, level: 'store_default', targetId: null },
    ])).toEqual({ created: 2, errors: [] });
    const { rows } = await ownerPool.query('SELECT * FROM discount_rule WHERE economic_group_id = $1 AND name = $2 ORDER BY level', [a.group.id, `LOTE ${mark}`]);
    expect(rows.map((r) => [r.level, r.category_id, r.product_id])).toEqual([['department', department, null], ['store_default', null, null]]);
    // A regra da loja inteira não pode sobrar para os outros testes.
    await committed(a.admin, (client) => client.query('SELECT app.end_discount_rules($1::uuid[])', [rows.map((r) => r.id)]));

    const bad = await createAs(a.admin, 'Com erro', [
      { ...base, line: 1, level: 'category', targetId: department },
      { ...base, line: 2, level: 'department', targetId: null },
      { ...base, line: 3, level: 'department', targetId: department, percent: 10 },
      { ...base, line: 4, level: 'department', targetId: department, buyQuantity: 2, payQuantity: 2 },
      { line: 5, kind: 'promotion', percent: 10, level: 'department', targetId: department, stacking: 'exclusive', branchId: null, start: day(0), end: null },
      { line: 6, kind: 'promotion', promoPrice: 10, level: 'department', targetId: department, stacking: 'exclusive', branchId: null, start: day(0), end: day(2) },
    ]);
    expect(bad.created).toBe(0);
    expect(bad.errors.map((e) => [e.line, e.sqlstate, e.constraint])).toEqual([
      [1, 'FA702', null], [2, '23514', 'discount_rule_target_check'], [3, '23514', 'discount_rule_fields_check'],
      [4, '23514', 'discount_rule_pay_check'], [5, '23514', 'discount_rule_promotion_check'], [6, '23514', 'discount_rule_fields_check'],
    ]);
  });
});

describe('grade de descontos (retaguarda)', () => {
  const page = (user, filter = {}) => readAs(user, 'SELECT app.discount_rule_page($1::jsonb) AS r', [JSON.stringify(filter)]).then((rows) => rows[0].r);
  const endMany = (user, ids) => committed(user, (client) => client.query('SELECT app.end_discount_rules($1::uuid[]) AS n', [ids]).then((r) => r.rows[0].n));

  it('traz os dados do produto e filtra por cada campo da grade', async () => {
    const item = await product();
    const mark = tag();
    const level = async (n, parent, name) => (await ownerPool.query('INSERT INTO product_category (economic_group_id, level, parent_id, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, n, parent, name])).rows[0].id;
    const sub = { department: `DEPTO ${mark.toUpperCase()}`, category: `CATEGORIA ${mark.toUpperCase()}`, name: `SUBCATEGORIA ${mark.toUpperCase()}` };
    sub.id = await level(3, await level(2, await level(1, null, sub.department), sub.category), sub.name);
    await ownerPool.query('UPDATE product SET catalog_product_id = NULL, own_ncm = $2, own_manufacturer = $3, category_id = $4 WHERE id = $1',
      [item.id, '30049099', `Laboratório Ácme ${mark}`, sub.id]);
    const onProduct = await rule(a.admin, { name: `Grade produto ${mark}`, level: 'product', productLookup: String(item.code), percent: 12, branchId: a.branch1.id, stacking: 'exclusive' });
    const network = await rule(a.admin, { name: `Grade rede ${mark}`, kind: 'coupon', coupon: `G${mark.toUpperCase()}`, percent: 5, validFrom: '2099-01-01T00:00:00Z', validTo: '2099-02-01T00:00:00Z' });
    const onCategory = await rule(a.admin, { name: `Grade categoria ${mark}`, level: 'subcategory', categoryId: sub.id, percent: 3 });
    const ids = async (filter) => (await page(a.admin, { query: mark, ...filter })).rows.map((r) => r.id).sort();
    const sorted = (...list) => [...list].sort();

    const all = await page(a.admin, { query: mark });
    expect(all).toMatchObject({ total: 3, page: 1, page_size: 50 });
    expect(all.rows.find((r) => r.id === onProduct)).toMatchObject({
      status: 'active', product_id: item.id, product_code: Number(item.code), barcode: item.barcode, ncm: '30049099',
      manufacturer: `Laboratório Ácme ${mark}`.toUpperCase(), department: sub.department, category: sub.category, subcategory: sub.name,
      target_name: expect.any(String), branch_id: a.branch1.id, stacking: 'exclusive',
    });
    expect(all.rows.find((r) => r.id === network)).toMatchObject({ status: 'scheduled', product_id: null, product_code: null, barcode: null, ncm: null, target_name: null });
    expect(all.rows.find((r) => r.id === onCategory)).toMatchObject({ product_id: null, target_name: sub.name, subcategory: sub.name, department: sub.department });
    expect(all.rows[0]).not.toHaveProperty('product_search');

    // Busca: código, código de barras, nome do produto e nome do desconto (sem acento nem caixa).
    expect((await page(a.admin, { query: String(item.code) })).rows.map((r) => r.id)).toContain(onProduct);
    expect((await page(a.admin, { query: item.barcode })).rows.map((r) => r.id)).toEqual([onProduct]);
    expect(await ids({ query: `GRADE CATEGORIA ${mark}` })).toEqual([onCategory]);
    expect(await ids({ manufacturer: `laboratorio acme ${mark}` })).toEqual([onProduct]);
    expect(await ids({ ncm: '3004.90' })).toEqual([onProduct]);
    expect(await ids({ ncm: '9999' })).toEqual([]);
    expect(await ids({ grouping: sub.name.toUpperCase() })).toEqual(sorted(onProduct, onCategory));
    expect(await ids({ kind: 'coupon' })).toEqual([network]);
    expect(await ids({ stacking: 'exclusive' })).toEqual([onProduct]);
    expect(await ids({ level: 'subcategory' })).toEqual([onCategory]);
    expect(await ids({ branch: a.branch1.id })).toEqual([onProduct]);
    expect(await ids({ branch: 'network' })).toEqual(sorted(network, onCategory));
    expect(await ids({ status: 'scheduled' })).toEqual([network]);
    expect(await ids({ status: 'active' })).toEqual(sorted(onProduct, onCategory));
    expect(await ids({ startFrom: '2098-12-31T00:00:00Z', startTo: '2099-01-02T00:00:00Z' })).toEqual([network]);
    expect(await ids({ endFrom: '2099-01-31T00:00:00Z', endTo: '2099-02-02T00:00:00Z' })).toEqual([network]);
    expect(await ids({ endTo: '2098-01-01T00:00:00Z' })).toEqual([]);
    // O curinga do LIKE digitado no filtro é texto comum.
    expect(await ids({ manufacturer: '%' })).toEqual([]);

    // Paginação: o total é o do filtro; a página traz só o pedaço dela.
    const first = await page(a.admin, { query: mark, pageSize: 2 });
    const second = await page(a.admin, { query: mark, pageSize: 2, page: 2 });
    expect([first.total, first.rows.length, second.rows.length]).toEqual([3, 2, 1]);
    expect(new Set([...first.rows, ...second.rows].map((r) => r.id)).size).toBe(3);

    // Quem não vê regras não vê nada; outro grupo também não. Filtro malformado é recusado.
    expect((await page(operator, { query: mark })).total).toBe(0);
    expect((await page(b.admin, { query: mark })).total).toBe(0);
    await expect(page(a.admin, { status: 'qualquer' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(page(a.admin, { branch: 'abc' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(page(a.admin, { startFrom: 'ontem' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(page(a.admin, { page: 'x' })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('encerra vários de uma vez, tudo ou nada, e mantém o histórico', async () => {
    const mark = tag();
    const [one, two, three] = [await rule(a.admin, { name: `Lote 1 ${mark}` }), await rule(a.admin, { name: `Lote 2 ${mark}` }), await rule(a.admin, { name: `Lote 3 ${mark}` })];
    const foreign = await rule(b.admin, { name: `Lote fora ${mark}` });
    // Sem permissão, lista vazia, de outro grupo ou já encerrado: nada muda.
    await expect(endMany(manager, [one, two])).rejects.toSatisfy(hasCode('FA002'));
    await expect(endMany(a.admin, [])).rejects.toSatisfy(hasCode('FA005'));
    await expect(endMany(a.admin, null)).rejects.toSatisfy(hasCode('FA005'));
    await expect(endMany(a.admin, [one, foreign])).rejects.toSatisfy(hasCode('FA006'));
    expect((await page(a.admin, { query: mark, status: 'active' })).total).toBe(3);

    // O id repetido conta uma vez.
    expect(await endMany(a.admin, [one, two, one])).toBe(2);
    await expect(endMany(a.admin, [two, three])).rejects.toSatisfy(hasCode('FA006'));
    expect((await page(a.admin, { query: mark })).rows.map((r) => r.id)).toEqual([three]);
    const history = await page(a.admin, { query: mark, status: 'ended' });
    expect(history.rows.map((r) => r.id).sort()).toEqual([one, two].sort());
    expect(history.rows.every((r) => r.status === 'ended' && r.ended_at !== null)).toBe(true);
    expect((await page(a.admin, { query: mark, status: 'all' })).total).toBe(3);
    // Nada foi apagado fisicamente.
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM discount_rule WHERE id = ANY($1::uuid[]) AND deleted_at IS NOT NULL', [[one, two]])).rows[0].n).toBe(2);
    expect((await ownerPool.query('SELECT deleted_at FROM discount_rule WHERE id = $1', [foreign])).rows[0].deleted_at).toBeNull();
  });
});

describe('prorrogar descontos', () => {
  const day = (offset = 0) => new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10);
  const endOf = (offset) => new Date(`${day(offset + 1)}T03:00:00.000Z`).toISOString();
  const extend = (user, rows) => committed(user, (client) => client.query('SELECT app.extend_discount_rules($1::jsonb) AS r', [JSON.stringify(rows)]).then((r) => r.rows[0].r));
  const saved = async (id) => (await ownerPool.query('SELECT * FROM discount_rule WHERE id = $1', [id])).rows[0];
  const extensions = async (id) => (await ownerPool.query('SELECT * FROM discount_extension WHERE discount_rule_id = $1 ORDER BY created_at, id', [id])).rows;
  const errorsOf = (result) => Object.fromEntries(result.errors.map((e) => [e.id, e.sqlstate]));
  const ending = (user) => readAs(user, 'SELECT app.discounts_ending() AS r').then((rows) => rows[0].r);
  // Cada desconto num produto próprio, para não mexer no preço dos outros testes.
  const on = async (data, item) => rule(a.admin, { level: 'product', productLookup: String((item ?? await product()).code), ...data });
  // Promoção de preço fixo, com o período que o teste pedir (inclusive já vencida).
  const fixed = async (item, from, to, branchId = null) => (await ownerPool.query(
    "INSERT INTO discount_rule (economic_group_id, branch_id, name, kind, level, product_id, promo_price, stacking, valid_from, valid_to) VALUES ($1, $2, 'PRECO FIXO', 'promotion', 'product', $3, 5, 'exclusive', $4, $5) RETURNING id",
    [a.group.id, branchId, item.id, endOf(from - 1), endOf(to)],
  )).rows[0].id;

  it('muda só a data final, em lote, desce para o PDV e registra quem prorrogou', async () => {
    const one = await on({ name: 'Prorroga 1', kind: 'promotion', validTo: endOf(1) });
    const two = await on({ name: 'Prorroga 2', validFrom: endOf(4), validTo: endOf(6) });
    const before = await saved(one);
    const sync = async () => BigInt((await ownerPool.query("SELECT max(xid)::text AS n FROM sync_change WHERE entity = 'discount_rule' AND entity_id = $1", [one])).rows[0].n);
    const mark = await sync();
    expect(await extend(a.admin, [{ id: one, end: day(10) }, { id: two, end: day(36) }])).toEqual({ extended: 2, renewed: 0, errors: [] });
    const after = await saved(one);
    expect(after.valid_to.toISOString()).toBe(endOf(10));
    const same = ({ valid_to, version, updated_at, updated_by, trace_id, ...rest }) => rest; // eslint-disable-line no-unused-vars
    expect(same(after)).toEqual(same(before));
    expect((await saved(two)).valid_to.toISOString()).toBe(endOf(36));
    expect((await sync()) > mark).toBe(true);
    const [log] = await extensions(one);
    expect(log).toMatchObject({ result_rule_id: one, extended_by: a.admin.id });
    expect([log.previous_end.toISOString(), log.new_end.toISOString()]).toEqual([endOf(1), endOf(10)]);
    const page = (await readAs(a.admin, 'SELECT app.discount_rule_page($1::jsonb) AS r', [JSON.stringify({ query: 'prorroga 1' })]))[0].r;
    expect(page.rows.find((r) => r.id === one).extension).toMatchObject({ user_name: expect.any(String) });
    expect(new Date(page.rows.find((r) => r.id === one).extension.previous_end).toISOString()).toBe(endOf(1));
    expect(await readAs(b.admin, 'SELECT id FROM v_discount_extension')).toEqual([]);
    expect(await readAs(operator, 'SELECT id FROM v_discount_extension')).toEqual([]);
  });

  it('tudo ou nada: data que não avança, sem data final, encerrado, de outro grupo e sem permissão', async () => {
    const good = await on({ name: 'Boa', validTo: endOf(1) });
    const back = await on({ name: 'Volta', validTo: endOf(5) });
    const open = await on({ name: 'Sem fim' });
    const ended = await on({ name: 'Encerrada', validTo: endOf(5) });
    await committed(a.admin, (client) => client.query('SELECT app.end_discount_rule($1)', [ended]));
    const foreign = await rule(b.admin, { name: 'De fora', validTo: endOf(5) });
    const result = await extend(a.admin, [
      { id: good, end: day(9) }, { id: back, end: day(5) }, { id: open, end: day(9) }, { id: ended, end: day(9) }, { id: foreign, end: day(9) },
    ]);
    expect(result).toMatchObject({ extended: 0, renewed: 0 });
    expect(errorsOf(result)).toEqual({ [back]: 'FA467', [open]: 'FA466', [ended]: 'FA006', [foreign]: 'FA006' });
    expect((await saved(good)).valid_to.toISOString()).toBe(endOf(1));
    expect(await extensions(good)).toEqual([]);
    expect(errorsOf(await extend(manager, [{ id: good, end: day(9) }]))).toEqual({ [good]: 'FA002' });
    expect(errorsOf(await extend(a.admin, [{ id: good, end: '2027-02-31' }]))).toEqual({ [good]: 'FA564' });
    for (const rows of [[], null, [{ id: good, end: day(9) }, { id: good, end: day(10) }], [{ end: day(9) }, { end: day(8) }]]) {
      await expect(extend(a.admin, rows)).rejects.toSatisfy(hasCode('FA005'));
    }
  });

  it('o vencido é encerrado e nasce outro igual, começando hoje (inclusive cupom, de código único)', async () => {
    const item = await product();
    const old = await fixed(item, -10, -3, a.branch1.id);
    const coupon = `V${tag().toUpperCase()}`;
    const expired = await on({ name: 'Cupom vencido', kind: 'coupon', coupon, validFrom: endOf(-10), validTo: endOf(-2) });
    // Vencido não prorroga para um dia que já passou.
    expect(errorsOf(await extend(a.admin, [{ id: old, end: day(-1) }]))).toEqual({ [old]: 'FA467' });
    expect(await extend(a.admin, [{ id: old, end: day(7) }, { id: expired, end: day(7) }])).toEqual({ extended: 0, renewed: 2, errors: [] });
    const before = await saved(old);
    expect(before.deleted_at).not.toBeNull();
    expect(before.valid_to.toISOString()).toBe(endOf(-3));
    const [log] = await extensions(old);
    const fresh = await saved(log.result_rule_id);
    expect(fresh).toMatchObject({ name: before.name, kind: 'promotion', product_id: item.id, branch_id: a.branch1.id, promo_price: '5.00', stacking: 'exclusive', deleted_at: null });
    expect([fresh.valid_from.toISOString(), fresh.valid_to.toISOString()]).toEqual([endOf(-1), endOf(7)]);
    expect((await saved((await extensions(expired))[0].result_rule_id)).coupon).toBe(coupon);
    // O antigo já foi trocado: não dá para prorrogar de novo.
    expect(errorsOf(await extend(a.admin, [{ id: old, end: day(9) }]))).toEqual({ [old]: 'FA006' });
  });

  it('preço fixo não passa por cima de outra promoção do mesmo produto e da mesma abrangência', async () => {
    const item = await product();
    const first = await fixed(item, -2, 2);
    const next = await fixed(item, 5, 8);
    const other = await fixed(item, 5, 8, a.branch1.id);
    expect(errorsOf(await extend(a.admin, [{ id: first, end: day(5) }]))).toEqual({ [first]: 'FA468' });
    expect(await extend(a.admin, [{ id: first, end: day(4) }, { id: other, end: day(20) }])).toEqual({ extended: 2, renewed: 0, errors: [] });
    await committed(a.admin, (client) => client.query('SELECT app.end_discount_rule($1)', [next]));
    expect(await extend(a.admin, [{ id: first, end: day(5) }])).toEqual({ extended: 1, renewed: 0, errors: [] });
  });

  it('o fim só anda para a frente, mesmo direto na tabela', async () => {
    const live = await on({ name: 'Direto', validTo: endOf(5) });
    const past = await fixed(await product(), -9, -5);
    for (const [id, value] of [[live, endOf(4)], [live, null], [past, endOf(5)]]) {
      await expect(ownerPool.query('UPDATE discount_rule SET valid_to = $2 WHERE id = $1', [id, value])).rejects.toSatisfy(hasCode('FA104'));
    }
  });

  it('aviso do login: termina hoje, amanhã ou depois de amanhã, só para quem pode prorrogar', async () => {
    await ownerPool.query('UPDATE discount_rule SET deleted_at = now() WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id]);
    expect(await ending(a.admin)).toEqual({ from: day(0), to: day(2), total: 0, rows: [] });
    const item = await product();
    const list = [];
    for (const offset of [2, 0, 1]) list.push(await on({ name: `Fim ${offset}`, validTo: endOf(offset), branchId: a.branch1.id }, item));
    await on({ name: 'Fim 3', validTo: endOf(3) });
    await on({ name: 'Sem fim' });
    await fixed(item, -5, -1);
    const found = await ending(a.admin);
    expect(found.total).toBe(3);
    expect(found.rows.map((r) => [r.id, r.last_day])).toEqual([[list[1], day(0)], [list[2], day(1)], [list[0], day(2)]]);
    expect(found.rows[0]).toMatchObject({ name: 'FIM 0', level: 'product', branch_name: a.branch1.name, target_name: expect.any(String) });
    for (const user of [manager, operator, b.admin]) expect((await ending(user)).total).toBe(0);
    // Prorrogado sai do aviso; a lista traz no máximo 10, com o total certo.
    await extend(a.admin, [{ id: list[1], end: day(9) }]);
    for (let n = 0; n < 10; n += 1) await on({ name: `Muitos ${n}`, validTo: endOf(1) }, item);
    const many = await ending(a.admin);
    expect([many.total, many.rows.length]).toEqual([12, 10]);
    expect(many.rows.some((r) => r.id === list[1])).toBe(false);
  });
});

describe('consulta de preços (à vista, sem cliente)', () => {
  const lookup = (user, branch, code) =>
    readAs(user, 'SELECT app.price_lookup($1, $2) AS r', [branch.id, code]).then((rows) => rows[0].r);

  it('traz o preço da filial com os descontos que valem para dinheiro e sem cliente', async () => {
    await ownerPool.query('UPDATE discount_rule SET deleted_at = now() WHERE economic_group_id = $1 AND deleted_at IS NULL', [a.group.id]);
    const item = await product();
    // Sem desconto: o preço de tabela, achado pelo código de barras com ou sem os zeros à esquerda.
    expect(await lookup(a.admin, a.branch1, item.barcode)).toMatchObject({
      found: true, barcode: item.barcode, price: 10, list_price: 10,
    });
    expect((await lookup(a.admin, a.branch1, `  ${item.barcode.replace(/^0+/, '')} `)).found).toBe(true);
    expect(await lookup(a.admin, a.branch1, '0000000000000')).toEqual({ found: false });

    await rule(a.admin, { level: 'product', productLookup: String(item.code), percent: 10, branchId: a.branch1.id });
    await rule(a.admin, { kind: 'payment_method', paymentMethod: 'cash', percent: 5 });
    // Não entram: outra forma de pagamento, grupo de cliente e cupom.
    await rule(a.admin, { kind: 'payment_method', paymentMethod: 'pix', percent: 40 });
    const group = await saveGroup(a.admin, null, `Consulta ${tag()}`);
    await rule(a.admin, { kind: 'customer_group', customerGroupId: group, percent: 40 });
    await rule(a.admin, { kind: 'coupon', coupon: `C${tag().toUpperCase()}`, percent: 40 });
    // Leve 3 pague 2 não vale para uma unidade.
    await rule(a.admin, { kind: 'buy_x_pay_y', level: 'product', productLookup: String(item.code), buyQuantity: 3, payQuantity: 2, stacking: 'exclusive', percent: null });

    expect(await lookup(a.admin, a.branch1, item.barcode)).toMatchObject({ price: 8.5, list_price: 10 });
    // Na outra filial a regra do produto não vale; o preço próprio da filial passa na frente do da rede.
    expect(await lookup(a.admin, a.branch2, item.barcode)).toMatchObject({ price: 9.5, list_price: 10 });
    await committed(a.admin, (client) => client.query('SELECT app.set_product_price($1, $2, 20, NULL)', [item.id, a.branch2.id]));
    expect(await lookup(a.admin, a.branch2, item.barcode)).toMatchObject({ price: 19, list_price: 20 });
  });

  it('produto sem preço vem sem valor; sem permissão ou de outro grupo é recusado', async () => {
    const noPrice = await committed(a.admin, async (client) => {
      const { rows } = await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Sem preço ${tag()}`, barcode: gtin() })]);
      return (await client.query('SELECT code FROM product_barcode WHERE product_id = $1', [rows[0].id])).rows[0].code;
    });
    expect(await lookup(a.admin, a.branch1, noPrice)).toMatchObject({ found: true, price: null, list_price: null });
    // Quem vende consulta na própria filial; fora dela, não.
    expect((await lookup(operator, a.branch1, noPrice)).found).toBe(true);
    await expect(lookup(operator, a.branch2, noPrice)).rejects.toSatisfy(hasCode('FA002'));
    await expect(lookup(a.noBranchUser, a.branch1, noPrice)).rejects.toSatisfy(hasCode('FA002'));
    await expect(lookup(b.admin, a.branch1, noPrice)).rejects.toSatisfy(hasCode('FA002'));
    // A permissão própria basta, sem ver produtos nem vender.
    const kiosk = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Consulta ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [kiosk.id, a.branch1.id]);
    const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `CONSULTA ${tag()}`])).rows[0];
    await ownerPool.query(`INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'prices.lookup'`, [role.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [kiosk.id, role.id, a.branch1.id]);
    expect((await lookup(kiosk, a.branch1, noPrice)).found).toBe(true);
  });
});
