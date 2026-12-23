import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Orçamento vindo do PDV, plaquinha, validade por filial e vendedor na venda.
let a;
let b;
let operator;
let clerk;
let outsider;
let product;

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
const iso = (offsetMs = 0) => new Date(Date.now() + offsetMs).toISOString();
const DAY = 86400000;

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
const person = async (roleName) => {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${roleName} ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  if (roleName) {
    const role = (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, roleName])).rows[0];
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  }
  return user;
};

let number = 0;
const quote = (overrides = {}, items = null) => {
  number += 1;
  const lines = items ?? [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 1, total: 19 }];
  const subtotal = lines.reduce((sum, i) => sum + Math.round(i.quantity * i.unit_price * 100) / 100, 0);
  const discount = lines.reduce((sum, i) => sum + i.discount, 0);
  return {
    id: uuidV7(), number, seller_id: clerk.id, customer_id: null, card_number: null, quoted_at: iso(),
    items: lines, subtotal, discount_total: discount, total: subtotal - discount, ...overrides,
  };
};
const row = async (id) => (await ownerPool.query('SELECT * FROM quote WHERE id = $1', [id])).rows[0];
const spDate = (value) => new Date(value).toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  operator = await person('OPERADOR DE CAIXA');
  clerk = await person('BALCONISTA');
  outsider = await person(null);
  const catalogId = (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [JSON.stringify({
    sourceKey: `orc-${tag()}`, name: 'Produto do orçamento',
  })])).rows[0].id;
  product = await committed(a.admin, async (client) => {
    const { rows } = await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({
      displayName: `Produto ${tag()}`, barcode: gtin(), catalogProductId: catalogId,
    })]);
    await client.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id };
  });
});
afterAll(closePools);

describe('orçamento vindo do PDV', () => {
  it('grava com código, vendedor, itens e validade até o fim do dia', async () => {
    const payload = quote({ card_number: 12 }, [
      { id: uuidV7(), line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 1, total: 19, release: { supervisor_id: operator.id, reason: ' Cliente fiel ' } },
      { id: uuidV7(), line: 2, product_id: product.id, quantity: 0.5, unit_price: 10, discount: 0, total: 5 },
    ]);
    expect(codes(await push([['quote', payload]]))).toEqual([['applied', null]]);
    const saved = await row(payload.id);
    const terminalNumber = (await ownerPool.query('SELECT number FROM terminal WHERE id = $1', [a.terminal1.id])).rows[0].number;
    expect(saved).toMatchObject({
      code: `O${terminalNumber}-${String(payload.number).padStart(6, '0')}`, status: 'open', seller_id: clerk.id, card_number: 12,
      branch_id: a.branch1.id, replaced_by: null,
    });
    expect([saved.subtotal, saved.discount_total, saved.total].map(Number)).toEqual([25, 1, 24]);
    // Validade 0: vence à meia-noite do dia da loja.
    expect(spDate(saved.expires_at.getTime() - 1)).toBe(spDate(payload.quoted_at));
    expect(spDate(saved.expires_at)).not.toBe(spDate(payload.quoted_at));
    const items = (await ownerPool.query('SELECT line, quantity::float, released_by, release_reason FROM quote_item WHERE quote_id = $1 ORDER BY line', [payload.id])).rows;
    expect(items).toEqual([
      { line: 1, quantity: 2, released_by: operator.id, release_reason: 'CLIENTE FIEL' },
      { line: 2, quantity: 0.5, released_by: null, release_reason: null },
    ]);
  });

  it('validade da filial em dias', async () => {
    await committed(a.admin, (client) => client.query('SELECT app.set_branch_sale_settings($1, 3, true)', [a.branch1.id]));
    const payload = quote();
    await push([['quote', payload]]);
    const saved = await row(payload.id);
    const expected = new Date(`${spDate(payload.quoted_at)}T12:00:00Z`);
    expected.setUTCDate(expected.getUTCDate() + 4);
    expect(spDate(saved.expires_at)).toBe(expected.toISOString().slice(0, 10));
    await committed(a.admin, (client) => client.query('SELECT app.set_branch_sale_settings($1, 0, false)', [a.branch1.id]));
  });

  it('a plaquinha passa para o orçamento mais novo; o que chega atrasado já chega substituído', async () => {
    const first = quote({ card_number: 40, quoted_at: iso(-60000) });
    const second = quote({ card_number: 40 });
    const late = quote({ card_number: 40, quoted_at: iso(-30000) });
    expect(codes(await push([['quote', first], ['quote', second], ['quote', late]]))).toEqual([['applied', null], ['applied', null], ['applied', null]]);
    expect(await row(first.id)).toMatchObject({ status: 'replaced', replaced_by: second.id });
    expect(await row(second.id)).toMatchObject({ status: 'open', replaced_by: null });
    expect(await row(late.id)).toMatchObject({ status: 'replaced', replaced_by: second.id });
    // Sem plaquinha, nada é substituído.
    const loose = [quote(), quote()];
    await push(loose.map((q) => ['quote', q]));
    expect((await row(loose[0].id)).status).toBe('open');
  });

  it('a plaquinha é da loja: o mesmo número em outra loja não substitui', async () => {
    const other = { ...quote({ card_number: 50 }), seller_id: clerk.id };
    expect(codes(await push([['quote', other]], a.terminal2))).toEqual([['applied', null]]);
    await push([['quote', quote({ card_number: 50 })]]);
    expect(await row(other.id)).toMatchObject({ status: 'open', branch_id: a.branch2.id });
  });

  it('plaquinha de orçamento já vencido: o antigo fica vencido, não substituído', async () => {
    const old = quote({ card_number: 41, quoted_at: iso(-3 * DAY) });
    const fresh = quote({ card_number: 41 });
    await push([['quote', old], ['quote', fresh]]);
    expect(await row(old.id)).toMatchObject({ status: 'expired', replaced_by: null });
    expect((await row(fresh.id)).status).toBe('open');
  });

  it('fora do formato ou com contas que não fecham: conflito', async () => {
    const item = (over = {}) => [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 1, total: 19, ...over }];
    const bad = [
      quote({ total: 18 }),
      quote({ card_number: 0 }),
      quote({ card_number: 10000 }),
      quote({ card_number: '5' }),
      quote({ seller_id: null }),
      quote({ quoted_at: 'hoje' }),
      quote({ quoted_at: '2026-02-30T10:00:00Z' }),
      quote({ id: '019a0000-0000-4000-8000-000000000001' }),
      quote({}, item({ discount: 21, total: -1 })),
      quote({}, item({ total: 20 })),
      // Um item a mais e outro a menos: a soma bate, mas cada item precisa fechar.
      quote({ total: 29 }, [
        { id: uuidV7(), line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 1, total: 20 },
        { id: uuidV7(), line: 2, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 9 },
      ]),
      quote({}, item({ quantity: 0, total: -1 })),
      quote({}, item({ release: { supervisor_id: operator.id, reason: ' ' } })),
      quote({}, [...item(), { id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }]),
      quote({ items: [] }),
    ];
    expect(codes(await push(bad.map((q) => ['quote', q])))).toEqual(bad.map(() => ['conflict', 'FA883']));
    const once = quote();
    await push([['quote', once]]);
    expect(codes(await push([['quote', { ...once, id: uuidV7() }]]))).toEqual([['conflict', 'FA883']]);
    const foreignSeller = (await ownerPool.query("SELECT id FROM user_account WHERE economic_group_id = $1 LIMIT 1", [b.group.id])).rows[0].id;
    expect(codes(await push([['quote', quote({ seller_id: foreignSeller })]]))).toEqual([['conflict', 'FA004']]);
    expect(codes(await push([['quote', quote({}, item({ product_id: uuidV7() }))]]))).toEqual([['conflict', 'FA004']]);
  });

  it('o orçamento gravado não muda', async () => {
    const payload = quote();
    await push([['quote', payload]]);
    await expect(ownerPool.query('UPDATE quote SET total = 1 WHERE id = $1', [payload.id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(ownerPool.query('UPDATE quote SET seller_id = $2 WHERE id = $1', [payload.id, operator.id])).rejects.toSatisfy(hasCode('FA104'));
  });
});

describe('retaguarda e parâmetros', () => {
  it('lista com a situação de agora e detalhe para quem vê as vendas', async () => {
    const expired = quote({ quoted_at: iso(-2 * DAY), card_number: 77 });
    const open = quote({ card_number: 78 });
    await push([['quote', expired], ['quote', open]]);
    const manager = a.admin;
    const listed = await readAs(manager, 'SELECT * FROM app.list_quotes($1, NULL, NULL, NULL)', [a.branch1.id]);
    expect(listed.find((r) => r.id === expired.id)).toMatchObject({ status: 'expired', card_number: 77, item_count: 1, seller_name: clerk.name });
    expect(listed.find((r) => r.id === open.id)).toMatchObject({ status: 'open' });
    const onlyOpen = await readAs(manager, "SELECT id FROM app.list_quotes(NULL, NULL, NULL, 'open')");
    expect(onlyOpen.map((r) => r.id)).toContain(open.id);
    expect(onlyOpen.map((r) => r.id)).not.toContain(expired.id);
    const detail = (await readAs(manager, 'SELECT app.quote_detail($1) AS d', [open.id]))[0].d;
    expect(detail).toMatchObject({ status: 'open', card_number: 78, seller_name: clerk.name, items: [expect.objectContaining({ line: 1, quantity: 2 })] });
    expect(await readAs(operator, 'SELECT * FROM app.list_quotes()')).toEqual([]);
    expect((await readAs(operator, 'SELECT app.quote_detail($1) AS d', [open.id]))[0].d).toBeNull();
  });

  it('parâmetros da filial: quem mexe na estrutura; descem nos dados fiscais com o perfil do terminal', async () => {
    await expect(committed(operator, (client) => client.query('SELECT app.set_branch_sale_settings($1, 2, true)', [a.branch1.id])))
      .rejects.toSatisfy(hasCode('FA002'));
    for (const [days, pin] of [[91, false], [-1, false], [null, false], [2, null]]) {
      await expect(committed(a.admin, (client) => client.query('SELECT app.set_branch_sale_settings($1, $2, $3)', [a.branch1.id, days, pin])))
        .rejects.toSatisfy(hasCode('FA884'));
    }
    const fiscalXid = async () => (await ownerPool.query(
      "SELECT max(xid)::text AS x FROM sync_change WHERE entity = 'fiscal' AND entity_id = $1", [a.branch1.id],
    )).rows[0].x;
    const start = await fiscalXid();
    await committed(a.admin, (client) => client.query('SELECT app.set_branch_sale_settings($1, 2, true)', [a.branch1.id]));
    const afterSettings = await fiscalXid();
    expect(BigInt(afterSettings)).toBeGreaterThan(BigInt(start ?? 0));
    await ownerPool.query("UPDATE terminal SET profile = 'quote' WHERE id = $1", [a.terminal1.id]);
    expect(BigInt(await fiscalXid())).toBeGreaterThan(BigInt(afterSettings));
    const fiscal = (await ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS d', [a.branch1.id, a.terminal1.id])).rows[0].d;
    expect(fiscal).toMatchObject({ terminal_profile: 'quote', quote_validity_days: 2, seller_pin_required: true, fixed_seller_id: null });
    expect(Number(fiscal.last_quote_number)).toBe(number);
    await ownerPool.query("UPDATE terminal SET profile = 'cashier' WHERE id = $1", [a.terminal1.id]);
    await committed(a.admin, (client) => client.query('SELECT app.set_branch_sale_settings($1, 0, false)', [a.branch1.id]));
  });
});

describe('perfil do terminal', () => {
  it('quem aprova terminais troca o perfil; inválido ou terminal pendente, não', async () => {
    // O Gerente vê os terminais, mas quem troca o perfil é quem aprova.
    const manager = await person('GERENTE');
    for (const user of [operator, manager]) {
      await expect(committed(user, (client) => client.query("SELECT app.set_terminal_profile($1, 'quote')", [a.terminal1.id])))
        .rejects.toSatisfy(hasCode('FA002'));
    }
    for (const profile of ['balcao', null]) {
      await expect(committed(a.admin, (client) => client.query('SELECT app.set_terminal_profile($1, $2)', [a.terminal1.id, profile])))
        .rejects.toSatisfy(hasCode('FA218'));
    }
    await committed(a.admin, (client) => client.query("SELECT app.set_terminal_profile($1, 'quote')", [a.terminal1.id]));
    expect((await ownerPool.query('SELECT profile FROM terminal WHERE id = $1', [a.terminal1.id])).rows[0].profile).toBe('quote');
    await committed(a.admin, (client) => client.query("SELECT app.set_terminal_profile($1, 'cashier')", [a.terminal1.id]));
    const pending = (await ownerPool.query(
      "INSERT INTO terminal (branch_id, public_key) VALUES ($1, $2) RETURNING id", [a.branch1.id, `chave-${tag()}`],
    )).rows[0];
    await expect(committed(a.admin, (client) => client.query("SELECT app.set_terminal_profile($1, 'quote')", [pending.id])))
      .rejects.toSatisfy(hasCode('FA303'));
  });
});

describe('vendedor na venda', () => {
  it('grava o vendedor; sem permissão de orçar ou vender, alerta; de outro grupo, conflito', async () => {
    const session = uuidV7();
    await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
    let saleNumber = 900000 + randomInt(9000);
    const sale = (seller) => {
      saleNumber += 1;
      return {
        id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: seller,
        sold_at: iso(), fiscal_model: '65',
        items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
        payments: [{ id: uuidV7(), method: 'cash', amount: 10 }], subtotal: 10, discount_total: 0, total: 10,
      };
    };
    const byClerk = sale(clerk.id);
    const byOutsider = sale(outsider.id);
    const old = sale(undefined);
    expect(codes(await push([['sale', byClerk], ['sale', byOutsider], ['sale', old]]))).toEqual([['applied', null], ['applied', null], ['applied', null]]);
    const sellers = (await ownerPool.query('SELECT id, seller_id FROM sale WHERE id = ANY($1)', [[byClerk.id, byOutsider.id, old.id]])).rows;
    expect(Object.fromEntries(sellers.map((r) => [r.id, r.seller_id]))).toEqual({ [byClerk.id]: clerk.id, [byOutsider.id]: outsider.id, [old.id]: null });
    const alerts = (await ownerPool.query("SELECT sale_id FROM sale_alert WHERE kind = 'seller_permission' AND sale_id = ANY($1)", [[byClerk.id, byOutsider.id, old.id]])).rows;
    expect(alerts.map((r) => r.sale_id)).toEqual([byOutsider.id]);
    const foreignSeller = (await ownerPool.query('SELECT id FROM user_account WHERE economic_group_id = $1 LIMIT 1', [b.group.id])).rows[0].id;
    expect(codes(await push([['sale', sale(foreignSeller)]]))).toEqual([['conflict', 'FA004']]);
    expect(codes(await push([['sale', sale('nada')]]))).toEqual([['conflict', 'FA962']]);
    await expect(ownerPool.query('UPDATE sale SET seller_id = $2 WHERE id = $1', [byClerk.id, operator.id])).rejects.toSatisfy(hasCode('FA104'));
  });
});

describe('orçamento no caixa', () => {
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
  const lookup = (key, terminal) => asTerminal('SELECT app.pdv_quote($1) AS q', [key], terminal).then((r) => r.q);
  let session;
  let saleNumber = 800000 + randomInt(9000);
  const sale = (quoteId, overrides = {}) => {
    saleNumber += 1;
    return {
      id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: clerk.id,
      quote_id: quoteId, sold_at: iso(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 10 }], subtotal: 10, discount_total: 0, total: 10, ...overrides,
    };
  };
  const alertsOf = async (saleId) => (await ownerPool.query(
    "SELECT detail FROM sale_alert WHERE sale_id = $1 AND kind = 'quote_status'", [saleId],
  )).rows.map((r) => r.detail);

  beforeAll(async () => {
    session = uuidV7();
    await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
  });

  it('busca pela plaquinha ou pelo código; só da loja, aberto e válido', async () => {
    const open = quote({ card_number: 300 }, [
      { id: uuidV7(), line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 2, total: 18, release: { supervisor_id: operator.id, reason: 'Fiel' } },
    ]);
    const expired = quote({ card_number: 301, quoted_at: iso(-3 * DAY) });
    const replacedFirst = quote({ card_number: 302, quoted_at: iso(-60000) });
    const replacedSecond = quote({ card_number: 302 });
    await push([['quote', open], ['quote', expired], ['quote', replacedFirst], ['quote', replacedSecond]]);
    const other = { ...quote({ card_number: 303 }), seller_id: clerk.id };
    await push([['quote', other]], a.terminal2);
    const codeOf = async (id) => (await row(id)).code;

    const byCard = await lookup('300');
    expect(byCard).toMatchObject({ id: open.id, card_number: 300, seller_id: clerk.id, customer_id: null });
    expect(byCard.items).toEqual([{ line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 2, total: 18, release: { supervisor_id: operator.id, reason: 'FIEL' }, zero_stock_release: null, batch_id: null, controlled: null }]);
    expect((await lookup(` ${(await codeOf(open.id)).toLowerCase()} `)).id).toBe(open.id);
    // A plaquinha 302 aponta para o orçamento novo; o código do antigo diz que foi substituído.
    expect((await lookup('302')).id).toBe(replacedSecond.id);
    await expect(lookup(await codeOf(replacedFirst.id))).rejects.toSatisfy(hasCode('FA888'));
    await expect(lookup('301')).rejects.toSatisfy(hasCode('FA887'));
    await expect(lookup(await codeOf(expired.id))).rejects.toSatisfy(hasCode('FA887'));
    // Outra loja: não acha, nem pelo código.
    await expect(lookup('303')).rejects.toSatisfy(hasCode('FA885'));
    await expect(lookup(await codeOf(other.id))).rejects.toSatisfy(hasCode('FA885'));
    expect((await lookup('303', a.terminal2)).id).toBe(other.id);
    for (const key of ['', 'abc', '99999', 'O1-12', null]) await expect(lookup(key)).rejects.toSatisfy(hasCode('FA885'));

    const list = (await asTerminal('SELECT app.pdv_open_quotes() AS l')).l;
    const ids = list.map((q) => q.id);
    expect(ids).toContain(open.id);
    expect(ids).toContain(replacedSecond.id);
    for (const id of [expired.id, replacedFirst.id, other.id]) expect(ids).not.toContain(id);
    expect(list.find((q) => q.id === open.id)).toMatchObject({ card_number: 300, seller_name: clerk.name, item_count: 1 });
  });

  it('a venda fecha o orçamento; o que não está aberto vira alerta, e a venda vale', async () => {
    const q1 = quote({ card_number: 310 });
    const late = quote({ quoted_at: iso(-3 * DAY) });
    const other = { ...quote(), seller_id: clerk.id };
    await push([['quote', q1], ['quote', late]]);
    await push([['quote', other]], a.terminal2);

    const first = sale(q1.id);
    const second = sale(q1.id);
    const fromExpired = sale(late.id);
    const fromOther = sale(other.id);
    expect(codes(await push([['sale', first], ['sale', second], ['sale', fromExpired], ['sale', fromOther]])).map(([s]) => s))
      .toEqual(['applied', 'applied', 'applied', 'applied']);
    expect(await row(q1.id)).toMatchObject({ status: 'converted', converted_sale_id: first.id });
    await expect(lookup((await row(q1.id)).code)).rejects.toSatisfy(hasCode('FA886'));
    await expect(lookup('310')).rejects.toSatisfy(hasCode('FA885'));
    expect((await ownerPool.query('SELECT quote_id FROM sale WHERE id = $1', [first.id])).rows[0].quote_id).toBe(q1.id);
    expect(await alertsOf(first.id)).toEqual([]);
    expect(await alertsOf(second.id)).toEqual([{ quote_code: (await row(q1.id)).code, status: 'converted' }]);
    expect(await alertsOf(fromExpired.id)).toEqual([{ quote_code: (await row(late.id)).code, status: 'expired' }]);
    expect((await row(late.id)).status).toBe('open');
    expect(await alertsOf(fromOther.id)).toEqual([{ quote_code: (await row(other.id)).code, status: 'other_branch' }]);
    expect((await row(other.id)).status).toBe('open');
    // A plaquinha volta a ficar livre: novo orçamento nela não substitui o convertido.
    const reuse = quote({ card_number: 310 });
    await push([['quote', reuse]]);
    expect((await row(q1.id)).status).toBe('converted');
    expect((await row(reuse.id)).status).toBe('open');

    expect(codes(await push([['sale', sale(uuidV7())]]))).toEqual([['conflict', 'FA004']]);
    expect(codes(await push([['sale', sale('nada')]]))).toEqual([['conflict', 'FA962']]);
    await expect(ownerPool.query('UPDATE sale SET quote_id = NULL WHERE id = $1', [first.id])).rejects.toSatisfy(hasCode('FA104'));
    const detail = (await readAs(a.admin, 'SELECT app.sale_detail($1) AS d', [first.id]))[0].d;
    expect(detail).toMatchObject({ quote_id: q1.id, quote_code: (await row(q1.id)).code });
  });
});

describe('controlado no orçamento', () => {
  const lookup = async (key) => {
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await setTerminal(client, a.terminal1.id);
      return (await client.query('SELECT app.pdv_quote($1) AS q', [key])).rows[0].q;
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  };
  // Receita de teste (sem dados reais): o mesmo formato que o PDV manda no item da venda.
  const release = (over = {}) => ({
    id: uuidV7(), status: 'complete', pharmacist_id: operator.id, prescription_type: 'special_control',
    prescription_number: null, prescription_date: spDate(iso()), prescriber_name: 'Médica Teste', prescriber_council: 'CRM',
    prescriber_number: '12345', prescriber_state: 'PR', buyer_name: 'Comprador Teste', buyer_document_type: 'cpf',
    buyer_document: '11144477735', buyer_issuer: 'RFB', buyer_state: 'PR', patient_name: null, patient_age: null,
    patient_sex: null, ...over,
  });
  let batchId;
  const item = (over = {}) => [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10, ...over }];

  beforeAll(async () => {
    batchId = (await ownerPool.query(
      "INSERT INTO product_batch (economic_group_id, branch_id, product_id, batch_number, expires_on) VALUES ($1, $2, $3, $4, current_date + 90) RETURNING id",
      [a.group.id, a.branch1.id, product.id, `L${tag()}`],
    )).rows[0].id;
  });

  it('guarda a receita e o lote no item e devolve ao caixa', async () => {
    const controlled = release();
    const payload = quote({ card_number: 610 }, item({ batch_id: batchId, controlled }));
    expect(codes(await push([['quote', payload]]))).toEqual([['applied', null]]);
    const saved = (await ownerPool.query('SELECT batch_id, controlled FROM quote_item WHERE quote_id = $1', [payload.id])).rows[0];
    expect(saved).toEqual({ batch_id: batchId, controlled });
    const found = await lookup('610');
    expect(found.items[0]).toMatchObject({ batch_id: batchId, controlled });
    // Liberado sem saldo em lote: vai sem lote, com o motivo.
    const pending = { id: uuidV7(), status: 'pending', pharmacist_id: operator.id, pending_reason: 'Sem lote no sistema' };
    const loose = quote({ card_number: 611 }, item({ controlled: pending }));
    expect(codes(await push([['quote', loose]]))).toEqual([['applied', null]]);
    expect((await lookup('611')).items[0]).toMatchObject({ batch_id: null, controlled: pending });
    // Sem receita, como antes.
    const plain = quote({ card_number: 612 });
    await push([['quote', plain]]);
    expect((await lookup('612')).items[0]).toMatchObject({ batch_id: null, controlled: null });
  });

  it('receita fora do formato, lote de outro produto ou farmacêutico de fora: conflito', async () => {
    const bad = [
      quote({}, item({ batch_id: batchId, controlled: 'receita' })),
      quote({}, item({ batch_id: batchId, controlled: release({ id: 'x' }) })),
      quote({}, item({ batch_id: batchId, controlled: release({ status: 'done' }) })),
      quote({}, item({ batch_id: batchId, controlled: release({ pharmacist_id: null }) })),
      quote({}, item({ controlled: release() })),
      quote({}, item({ batch_id: 'lote', controlled: release() })),
    ];
    expect(codes(await push(bad.map((q) => ['quote', q])))).toEqual(bad.map(() => ['conflict', 'FA883']));
    const foreigner = (await ownerPool.query('SELECT id FROM user_account WHERE economic_group_id = $1 LIMIT 1', [b.group.id])).rows[0].id;
    expect(codes(await push([
      ['quote', quote({}, item({ batch_id: uuidV7(), controlled: release() }))],
      ['quote', quote({}, item({ batch_id: batchId, controlled: release({ pharmacist_id: foreigner }) }))],
    ]))).toEqual([['conflict', 'FA004'], ['conflict', 'FA004']]);
  });
});

describe('cadastro das plaquinhas', () => {
  const cards = (user, branch = a.branch1) => readAs(user, 'SELECT app.quote_cards($1) AS r', [branch.id]).then((r) => r[0].r);
  const create = (user, from, to, label = null, branch = a.branch1) =>
    committed(user, async (c) => (await c.query('SELECT app.create_quote_cards($1, $2, $3, $4) AS n', [branch.id, from, to, label])).rows[0].n);
  const update = (user, id, label, active, del = false) =>
    committed(user, (c) => c.query('SELECT app.update_quote_card($1, $2, $3, $4)', [id, label, active, del]));
  async function fiscalCards(terminal = a.terminal1) {
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await setTerminal(client, terminal.id);
      const { rows } = await client.query('SELECT app.pdv_pull(NULL, NULL, NULL, 5000) AS r');
      return rows[0].r.items.find((i) => i.type === 'fiscal').data.quote_cards;
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  }

  it('cadastra por faixa, sem repetir; recusa faixa inválida e quem não tem a permissão', async () => {
    await expect(create(a.oneBranchUser, 9001, 9003)).rejects.toSatisfy(hasCode('FA002'));
    for (const [from, to] of [[0, 3], [9001, 10000], [9005, 9001], [1, 501], [null, 3]]) {
      await expect(create(a.admin, from, to)).rejects.toSatisfy(hasCode('FA298'));
    }
    expect(await create(a.admin, 9001, 9003, '  Azul ')).toBe(3);
    expect(await create(a.admin, 9002, 9004)).toBe(1);
    const mine = (await cards(a.admin)).filter((c) => c.number >= 9001 && c.number <= 9004);
    expect(mine.map((c) => [c.number, c.label, c.active])).toEqual([[9001, 'Azul', true], [9002, 'Azul', true], [9003, 'Azul', true], [9004, null, true]]);
    // Outro grupo não enxerga nem mexe.
    await expect(cards(b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(update(b.admin, mine[0].id, 'X', true)).rejects.toSatisfy(hasCode('FA006'));
  });

  it('desliga, renomeia e exclui (lógico); a lista mostra o orçamento aberto na plaquinha', async () => {
    await create(a.admin, 9010, 9012);
    const [first, second, third] = (await cards(a.admin)).filter((c) => c.number >= 9010 && c.number <= 9012);
    await update(a.admin, first.id, 'Verde', false);
    await update(a.admin, third.id, null, null, true);
    const open = quote({ card_number: second.number });
    expect(codes(await push([['quote', open]]))).toEqual([['applied', null]]);
    const after = (await cards(a.admin)).filter((c) => c.number >= 9010 && c.number <= 9012);
    expect(after.map((c) => [c.number, c.label, c.active])).toEqual([[9010, 'Verde', false], [9011, null, true]]);
    expect(after[1].open_quote).toMatchObject({ code: expect.stringMatching(/^O\d+-\d{6,}$/), seller_name: clerk.name });
    expect(after[0].open_quote).toBeNull();
    expect((await ownerPool.query('SELECT deleted_at FROM quote_card WHERE id = $1', [third.id])).rows[0].deleted_at).not.toBeNull();
    // Excluída pode ser cadastrada de novo; o número não muda depois de criado.
    expect(await create(a.admin, 9012, 9012)).toBe(1);
    await expect(ownerPool.query('UPDATE quote_card SET number = 9013 WHERE id = $1', [first.id])).rejects.toThrow();
  });

  const state = async (from, to, user = a.admin) =>
    (await cards(user)).filter((c) => c.number >= from && c.number <= to).map((c) => [c.number, c.state]);
  const mark = (user, id, condition, note = null) =>
    committed(user, (c) => c.query('SELECT app.set_quote_card_condition($1, $2, $3)', [id, condition, note]));
  const history = async (id, user = a.admin) => (await readAs(user, 'SELECT app.quote_card_history($1) AS r', [id]))[0].r;
  /** A plaquinha já existia quando o orçamento de dias atrás foi feito. */
  const oldCards = (from, to) =>
    ownerPool.query("UPDATE quote_card SET seen_at = now() - interval '10 days' WHERE branch_id = $1 AND number BETWEEN $2 AND $3 AND deleted_at IS NULL", [a.branch1.id, from, to]);

  it('situação: disponível, em uso, não voltou (orçamento vencido) até dizer que está na loja', async () => {
    await create(a.admin, 9020, 9023);
    await oldCards(9020, 9022);
    expect(codes(await push([
      ['quote', quote({ card_number: 9020 })],
      ['quote', quote({ card_number: 9021, quoted_at: iso(-3 * DAY) })],
      // Vencido de antes de a plaquinha ser cadastrada: não conta.
      ['quote', quote({ card_number: 9023, quoted_at: iso(-3 * DAY) })],
    ]))).toEqual([['applied', null], ['applied', null], ['applied', null]]);
    expect(await state(9020, 9023)).toEqual([[9020, 'in_use'], [9021, 'not_returned'], [9022, 'available'], [9023, 'available']]);
    const late = (await cards(a.admin)).find((c) => c.number === 9021);
    expect(late.open_quote).toMatchObject({ code: expect.stringMatching(/^O/), seller_name: clerk.name });
    await mark(a.admin, late.id, 'ok');
    const back = (await cards(a.admin)).find((c) => c.number === 9021);
    expect([back.state, back.open_quote]).toEqual(['available', null]);
    expect((await history(late.id)).map((e) => e.kind)).toEqual(['checked', 'checked', 'registered']);
    // Saiu de novo em outro orçamento.
    await push([['quote', quote({ card_number: 9021 })]]);
    expect(await state(9021, 9021)).toEqual([[9021, 'in_use']]);
  });

  it('perdida e danificada: param de descer para o PDV, com quem marcou, observação e histórico', async () => {
    await create(a.admin, 9030, 9031);
    const [lost, damaged] = (await cards(a.admin)).filter((c) => c.number >= 9030 && c.number <= 9031);
    await push([['quote', quote({ card_number: 9030 })]]);
    const before = (await cards(a.admin)).find((c) => c.number === 9030);
    await mark(a.admin, lost.id, 'lost', '  Cliente levou ');
    await mark(a.admin, damaged.id, 'damaged');
    const now = (await cards(a.admin)).filter((c) => c.number >= 9030 && c.number <= 9031);
    expect(now.map((c) => [c.state, c.active, c.note, c.marked_by])).toEqual([
      ['lost', false, 'Cliente levou', a.admin.name], ['damaged', false, null, a.admin.name],
    ]);
    expect(now[0].marked_at).not.toBeNull();
    expect((await fiscalCards()).active.map((c) => c.number)).not.toEqual(expect.arrayContaining([9030]));
    expect((await fiscalCards()).active.map((c) => c.number)).not.toEqual(expect.arrayContaining([9031]));
    expect((await history(lost.id))[0]).toMatchObject({ kind: 'lost', note: 'Cliente levou', user_name: a.admin.name, quote_code: before.open_quote.code });
    // Apareceu: volta para o PDV.
    await mark(a.admin, lost.id, 'ok');
    expect((await history(lost.id)).map((e) => e.kind)).toEqual(['found', 'lost', 'registered']);
    expect((await fiscalCards()).active.map((c) => c.number)).toContain(9030);
    // Ligar pela alteração simples também tira a marca.
    await update(a.admin, damaged.id, null, true);
    expect(await state(9031, 9031)).toEqual([[9031, 'available']]);

    for (const [condition, note] of [[null, null], ['sumiu', null], ['lost', 'x'.repeat(201)]]) {
      await expect(mark(a.admin, lost.id, condition, note)).rejects.toSatisfy(hasCode('FA400'));
    }
    await expect(mark(a.oneBranchUser, lost.id, 'lost')).rejects.toSatisfy(hasCode('FA002'));
    await expect(mark(b.admin, lost.id, 'lost')).rejects.toSatisfy(hasCode('FA006'));
    await expect(history(lost.id, b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(history(lost.id, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(ownerPool.query("UPDATE quote_card_event SET note = 'x' WHERE quote_card_id = $1", [lost.id])).rejects.toSatisfy(hasCode('FA107'));
  });

  it('conferência: aponta as que faltam sem as em uso, e só marca as mostradas depois de confirmar', async () => {
    await create(a.admin, 9040, 9046);
    await oldCards(9040, 9046);
    const mine = (await cards(a.admin)).filter((c) => c.number >= 9040 && c.number <= 9046);
    const id = (n) => mine.find((c) => c.number === n).id;
    await push([['quote', quote({ card_number: 9041 })], ['quote', quote({ card_number: 9042, quoted_at: iso(-3 * DAY) })]]);
    await mark(a.admin, id(9043), 'lost');
    await mark(a.admin, id(9044), 'damaged');
    const typed = [9040, 9040, 9043, 9044, 9999];
    const preview = async (user, numbers) => (await readAs(user, 'SELECT app.preview_quote_card_check($1, $2) AS r', [a.branch1.id, numbers]))[0].r;
    const confirm = (user, numbers, missing) =>
      committed(user, async (c) => (await c.query('SELECT app.confirm_quote_card_check($1, $2, $3) AS r', [a.branch1.id, numbers, missing])).rows[0].r);
    const seen = await preview(a.admin, typed);
    expect(seen).toMatchObject({ present: 3, found: [9043], out_of_use: [9044], unknown: [9999] });
    const missing = seen.missing.filter((m) => m.number >= 9040 && m.number <= 9046);
    expect(missing.map((m) => m.number)).toEqual([9042, 9045, 9046]);
    // Só conferir não marca nenhuma como perdida.
    expect(await confirm(a.admin, [9040], [])).toEqual({ checked: 1, lost: 0 });
    // Em uso ou vista nunca vira perdida, mesmo se vier na lista.
    expect(await confirm(a.admin, typed, [id(9040), id(9041), id(9042), id(9045)])).toEqual({ checked: 3, lost: 2 });
    expect(await state(9040, 9046)).toEqual([
      [9040, 'available'], [9041, 'in_use'], [9042, 'lost'], [9043, 'available'], [9044, 'damaged'], [9045, 'lost'], [9046, 'available'],
    ]);
    expect((await history(id(9045)))[0]).toMatchObject({ kind: 'lost', note: 'Não estava na conferência.' });

    for (const numbers of [null, [], [0], [10000], [1, null]]) {
      await expect(preview(a.admin, numbers)).rejects.toSatisfy(hasCode('FA411'));
      await expect(confirm(a.admin, numbers, [])).rejects.toSatisfy(hasCode('FA411'));
    }
    await expect(preview(a.oneBranchUser, [1])).rejects.toSatisfy(hasCode('FA002'));
    await expect(confirm(a.oneBranchUser, [1], [])).rejects.toSatisfy(hasCode('FA002'));
    await expect(confirm(b.admin, [1], [])).rejects.toSatisfy(hasCode('FA006'));
  });

  it('descem para o PDV da filial só as ativas, e se a filial tem plaquinhas cadastradas', async () => {
    const down = await fiscalCards();
    expect(down.registered).toBe(true);
    const numbers = down.active.map((c) => c.number);
    expect(numbers).toEqual(expect.arrayContaining([9001, 9011, 9012]));
    expect(numbers).not.toContain(9010);
    expect(down.active.find((c) => c.number === 9001).label).toBe('Azul');
    // Filial sem nenhuma: o PDV segue com o número livre.
    expect(await fiscalCards(b.terminal1)).toEqual({ registered: false, active: [] });
  });
});
