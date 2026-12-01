import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Conferência do orçamento no caixa: o caixa sobe, depois da venda, o que aconteceu na conferência
// (quantidade digitada, reinício, produto fora do orçamento, liberação ou fim). A central guarda o
// registro, que não muda, e mostra na auditoria da venda.
let a;
let b;
let product;
let other;
let foreignProduct;
let operator;
let clerk;
let session;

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
const iso = () => new Date().toISOString();

async function run(setup, fn) {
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
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);
const asTerminal = (fn, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), fn);
let sequence = 0;
const push = (entries, terminal = a.terminal1) => asTerminal(async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results, terminal);
const codes = (results) => results.map((r) => [r.status, r.code]);
const line = (p, price, overrides = {}) => ({ id: uuidV7(), line: 1, product_id: p.id, quantity: 1, unit_price: price, discount: 0, total: price, ...overrides });

let quoteNumber = 300000 + randomInt(90000);
async function newQuote(terminal = a.terminal1) {
  quoteNumber += 1;
  const id = uuidV7();
  expect(codes(await push([['quote', {
    id, number: quoteNumber, seller_id: clerk.id, customer_id: null, card_number: null, quoted_at: iso(),
    items: [line(product, 10)], subtotal: 10, discount_total: 0, total: 10,
  }]], terminal))).toEqual([['applied', null]]);
  return id;
}
let saleNumber = 600000 + randomInt(90000);
async function newSale({ quoteId = null, terminal = a.terminal1, cash = session } = {}) {
  saleNumber += 1;
  const id = uuidV7();
  expect(codes(await push([['sale', {
    id, number: saleNumber, cash_session_id: cash, operator_id: operator.id, customer_id: null, seller_id: clerk.id,
    quote_id: quoteId, sold_at: iso(), fiscal_model: '65', items: [line(product, 10)],
    payments: [{ id: uuidV7(), method: 'cash', amount: 10, change: 0 }], subtotal: 10, discount_total: 0, total: 10,
  }]], terminal))).toEqual([['applied', null]]);
  return id;
}
const events = async (saleId) => (await ownerPool.query(
  'SELECT kind, product_id, quantity::float AS quantity, user_id FROM sale_checkout_event WHERE sale_id = $1 ORDER BY occurred_at, kind', [saleId],
)).rows;
const at = (offset) => new Date(Date.now() + offset * 1000).toISOString();

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const newProduct = (admin, price) => asUser(admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, price]);
    return { id: rows[0].id };
  });
  product = await newProduct(a.admin, 10);
  other = await newProduct(a.admin, 4);
  foreignProduct = await newProduct(b.admin, 4);
  const person = async (roleName) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${roleName} ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    const role = (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, roleName])).rows[0];
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [user.id, role.id]);
    return user;
  };
  operator = await person('Operador de caixa');
  clerk = await person('Balconista');
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 100 }]]);
});
afterAll(closePools);

describe('permissão', () => {
  it('existe, e só o Administrador tem de início', async () => {
    const { rows } = await ownerPool.query("SELECT module, name FROM permission WHERE code = 'pdv.checkout_release'");
    expect(rows).toEqual([{ module: 'Vendas', name: 'Liberar venda de orçamento sem conferência' }]);
    const given = await ownerPool.query(
      "SELECT count(*)::int AS n FROM role_permission rp JOIN permission p ON p.id = rp.permission_id WHERE p.code = 'pdv.checkout_release'",
    );
    expect(given.rows[0].n).toBe(0);
    const can = async (user) => (await ownerPool.query("SELECT app.user_has_permission($1, 'pdv.checkout_release', $2) AS ok", [user.id, a.branch1.id])).rows[0].ok;
    expect(await can(a.admin)).toBe(true);
    expect(await can(operator)).toBe(false);
  });
});

describe('conferência vinda do caixa', () => {
  it('guarda os registros da venda do orçamento, mostra na auditoria e ignora o reenvio', async () => {
    const saleId = await newSale({ quoteId: await newQuote() });
    const payload = {
      sale_id: saleId,
      events: [
        { kind: 'quantity', product_id: product.id, quantity: '24', user_id: operator.id, at: at(1) },
        { kind: 'added', product_id: other.id, quantity: '1.5', user_id: operator.id, at: at(2) },
        { kind: 'reset', user_id: operator.id, at: at(3) },
        { kind: 'complete', user_id: operator.id, at: at(4) },
      ],
    };
    expect(codes(await push([['sale_checkout', payload]]))).toEqual([['applied', null]]);
    const stored = [
      { kind: 'quantity', product_id: product.id, quantity: 24, user_id: operator.id },
      { kind: 'added', product_id: other.id, quantity: 1.5, user_id: operator.id },
      { kind: 'reset', product_id: null, quantity: null, user_id: operator.id },
      { kind: 'complete', product_id: null, quantity: null, user_id: operator.id },
    ];
    expect(await events(saleId)).toEqual(stored);
    const row = (await ownerPool.query('SELECT economic_group_id, branch_id FROM sale_checkout_event WHERE sale_id = $1 LIMIT 1', [saleId])).rows[0];
    expect(row).toEqual({ economic_group_id: a.group.id, branch_id: a.branch1.id });
    // Outra tentativa do mesmo envio (ou outro envio) não duplica.
    expect(codes(await push([['sale_checkout', { ...payload, events: [{ kind: 'release', user_id: a.admin.id, at: at(5) }] }]]))).toEqual([['applied', null]]);
    expect(await events(saleId)).toEqual(stored);

    const audit = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_audit($1) AS a', [saleId])).rows[0].a);
    const checkout = audit.filter((e) => e.kind.startsWith('checkout_'));
    const productRow = (await ownerPool.query('SELECT display_name, code FROM product WHERE id = $1', [product.id])).rows[0];
    expect(checkout.map((e) => e.kind)).toEqual(['checkout_quantity', 'checkout_added', 'checkout_reset', 'checkout_complete']);
    expect(checkout[0].data).toEqual({ by: operator.name, product: productRow.display_name, product_code: Number(productRow.code), quantity: 24 });
    expect(checkout[2].data).toEqual({ by: operator.name, product: null, product_code: null, quantity: null });
    // Outro grupo não vê.
    expect(await asUser(b.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_checkout_event WHERE sale_id = $1', [saleId])).rows[0].n)).toBe(0);
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_checkout_event WHERE sale_id = $1', [saleId])).rows[0].n)).toBe(4);
    // O registro não muda.
    await expect(ownerPool.query("UPDATE sale_checkout_event SET kind = 'reset', product_id = NULL, quantity = NULL WHERE sale_id = $1 AND kind = 'added'", [saleId]))
      .rejects.toSatisfy(hasCode('FA107'));
  });

  it('liberação do supervisor encerra a conferência', async () => {
    const saleId = await newSale({ quoteId: await newQuote() });
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: [{ kind: 'release', user_id: a.admin.id, at: at(1) }] }]])))
      .toEqual([['applied', null]]);
    expect(await events(saleId)).toEqual([{ kind: 'release', product_id: null, quantity: null, user_id: a.admin.id }]);
    const audit = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_audit($1) AS a', [saleId])).rows[0].a);
    expect(audit.find((e) => e.kind === 'checkout_release').data.by).toBe(a.admin.name);
  });

  it('venda sem orçamento, de outro terminal ou desconhecida: recusa', async () => {
    const done = [{ kind: 'complete', user_id: operator.id, at: at(1) }];
    const plain = await newSale();
    expect(codes(await push([['sale_checkout', { sale_id: plain, events: done }]]))).toEqual([['conflict', 'FA710']]);
    const quoted = await newSale({ quoteId: await newQuote() });
    expect(codes(await push([['sale_checkout', { sale_id: quoted, events: done }]], a.terminal2))).toEqual([['conflict', 'FA710']]);
    expect(codes(await push([['sale_checkout', { sale_id: uuidV7(), events: done }]]))).toEqual([['conflict', 'FA710']]);
    expect(await events(plain)).toEqual([]);
    expect(await events(quoted)).toEqual([]);
  });

  it('fora do formato: recusa sem gravar nada', async () => {
    const saleId = await newSale({ quoteId: await newQuote() });
    const done = { kind: 'complete', user_id: operator.id, at: at(9) };
    const bad = [
      { sale_id: 'x', events: [done] },
      { sale_id: saleId },
      { sale_id: saleId, events: [] },
      { sale_id: saleId, events: done },
      { sale_id: saleId, events: [...Array.from({ length: 500 }, () => ({ kind: 'reset', user_id: operator.id, at: at(1) })), done] },
      { sale_id: saleId, events: ['x', done] },
      { sale_id: saleId, events: [{ ...done, kind: 'other' }] },
      { sale_id: saleId, events: [{ kind: 'complete', at: at(1) }] },
      { sale_id: saleId, events: [{ ...done, user_id: 'x' }] },
      { sale_id: saleId, events: [{ kind: 'complete', user_id: operator.id }] },
      { sale_id: saleId, events: [{ ...done, at: '2026-12-01 10:00' }] },
      { sale_id: saleId, events: [{ ...done, product_id: product.id }] },
      { sale_id: saleId, events: [{ ...done, quantity: '1' }] },
      { sale_id: saleId, events: [{ kind: 'reset', user_id: operator.id, at: at(1), quantity: '1' }, done] },
      { sale_id: saleId, events: [{ kind: 'quantity', user_id: operator.id, at: at(1), quantity: '2' }, done] },
      { sale_id: saleId, events: [{ kind: 'quantity', product_id: product.id, user_id: operator.id, at: at(1) }, done] },
      { sale_id: saleId, events: [{ kind: 'added', product_id: 'x', quantity: '1', user_id: operator.id, at: at(1) }, done] },
      { sale_id: saleId, events: [{ kind: 'added', product_id: product.id, quantity: '1.2345', user_id: operator.id, at: at(1) }, done] },
      { sale_id: saleId, events: [{ kind: 'added', product_id: product.id, quantity: '-1', user_id: operator.id, at: at(1) }, done] },
      { sale_id: saleId, events: [{ kind: 'reset', user_id: operator.id, at: at(1) }] },
      { sale_id: saleId, events: [done, { kind: 'release', user_id: a.admin.id, at: at(10) }] },
    ];
    for (const payload of bad) {
      expect([bad.indexOf(payload), codes(await push([["sale_checkout", payload]]))]).toEqual([bad.indexOf(payload), [["conflict", "FA710"]]]);
    }
    // Zero passa no formato, mas não na tabela.
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: [{ kind: 'added', product_id: product.id, quantity: '0', user_id: operator.id, at: at(1) }, done] }]])))
      .toEqual([['conflict', 'FA710']]);
    expect(await events(saleId)).toEqual([]);
    // No limite: 500 registros e quantidade com 3 casas.
    const many = [
      ...Array.from({ length: 498 }, () => ({ kind: 'reset', user_id: operator.id, at: at(1) })),
      { kind: 'quantity', product_id: product.id, quantity: '999999.999', user_id: operator.id, at: at(2) },
      done,
    ];
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: many }]]))).toEqual([['conflict', 'FA710']]);
    many[498].quantity = '100000.000';
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: many }]]))).toEqual([['applied', null]]);
    expect((await events(saleId)).length).toBe(500);
  });

  it('pessoa ou produto de outro grupo: recusa', async () => {
    const saleId = await newSale({ quoteId: await newQuote() });
    const done = { kind: 'complete', user_id: operator.id, at: at(9) };
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: [{ ...done, user_id: b.admin.id }] }]]))).toEqual([['conflict', 'FA004']]);
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: [
      { kind: 'added', product_id: foreignProduct.id, quantity: '1', user_id: operator.id, at: at(1) }, done,
    ] }]]))).toEqual([['conflict', 'FA004']]);
    expect(await events(saleId)).toEqual([]);
  });

  it('venda cancelada ainda recebe a conferência', async () => {
    const saleId = await newSale({ quoteId: await newQuote() });
    await ownerPool.query("UPDATE sale SET canceled_at = now(), cancel_reason = 'Teste de cancelamento', deleted_at = now() WHERE id = $1", [saleId]);
    expect(codes(await push([['sale_checkout', { sale_id: saleId, events: [{ kind: 'complete', user_id: operator.id, at: at(1) }] }]])))
      .toEqual([['applied', null]]);
    expect((await events(saleId)).length).toBe(1);
  });
});
