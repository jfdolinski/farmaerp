import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Etapa 9 (Flow): o pedido do Flow desce como orçamento da loja, sem terminal nem vendedor; o caixa
// puxa pelo código F e a venda fecha o orçamento.
let a;
let b;
let product;
let byCode;
let inactive;
let noPrice;
let otherGroupBarcode;
let operator;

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
function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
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
const asWorker = (fn, worker = 'flow') =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), fn);
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);
const asTerminal = (fn, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), fn);

const create = (order, branch = a.branch1.id, worker = 'flow') =>
  asWorker(async (c) => (await c.query('SELECT app.flow_create_quote($1, $2::jsonb) AS r', [branch, JSON.stringify(order)])).rows[0].r, worker);
const cancel = (externalId, branch = a.branch1.id) =>
  asWorker(async (c) => (await c.query('SELECT app.flow_cancel_quote($1, $2) AS r', [branch, externalId])).rows[0].r);
const lookup = (key, terminal) => asTerminal(async (c) => (await c.query('SELECT app.pdv_quote($1) AS q', [key])).rows[0].q, terminal);
// Pedido de canal só vai ao caixa separado: a separação pronta com os mesmos itens do pedido.
async function separate(quoteId) {
  const { rows } = await ownerPool.query(
    `INSERT INTO quote_separation (economic_group_id, branch_id, quote_id, status, proposal_id, concluded_at)
     SELECT economic_group_id, branch_id, id, 'ready', uuidv7(), now() FROM quote WHERE id = $1 RETURNING id, proposal_id, economic_group_id`, [quoteId],
  );
  await ownerPool.query(
    `INSERT INTO quote_separation_item (economic_group_id, separation_id, proposal_id, line, product_id, quantity, unit_price, discount, total)
     SELECT $2, $3, $4, line, product_id, quantity, unit_price, discount, total FROM quote_item WHERE quote_id = $1 AND deleted_at IS NULL`,
    [quoteId, rows[0].economic_group_id, rows[0].id, rows[0].proposal_id],
  );
}
const row = async (id) => (await ownerPool.query('SELECT * FROM quote WHERE id = $1', [id])).rows[0];
const order = (overrides = {}) => ({
  id: `FLW-${tag()}`, fulfillment: 'pickup', prepaid: false,
  customer: { document: cpf(), name: 'Cliente do Flow', phone: '(41) 99999-0000', email: 'Cliente@Exemplo.com' },
  items: [{ barcode: product.barcode, quantity: '2', unit_price: '9.00' }],
  ...overrides,
});

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const newProduct = async (group, admin, price) => {
    const barcode = gtin();
    const id = await asUser(admin, async (c) => {
      const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode })]);
      if (price !== null) await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, price]);
      return rows[0].id;
    });
    const code = (await ownerPool.query('SELECT code FROM product WHERE id = $1', [id])).rows[0].code;
    return { id, barcode, code };
  };
  product = await newProduct(a.group, a.admin, 10);
  byCode = await newProduct(a.group, a.admin, 4.5);
  inactive = await newProduct(a.group, a.admin, 3);
  await ownerPool.query("UPDATE product_branch_status SET status = 'inactive' WHERE product_id = $1 AND branch_id = $2", [inactive.id, a.branch1.id]);
  noPrice = await newProduct(a.group, a.admin, null);
  otherGroupBarcode = (await newProduct(b.group, b.admin, 10)).barcode;
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role.id, a.branch1.id]);
});
afterAll(closePools);

describe('pedido do Flow vira orçamento', () => {
  it('entrega com endereço, já pago; preço da loja e o do Flow como desconto; cliente novo pelo CPF', async () => {
    const data = order({
      fulfillment: 'delivery', delivery_address: ' Rua das Flores, 10 - Centro ', prepaid: true, note: ' Portão azul ',
      items: [{ barcode: product.barcode, quantity: '2', unit_price: '9.00' }, { product_code: String(byCode.code), quantity: '1' }],
    });
    const result = await create(data);
    expect(result).toMatchObject({ created: true });
    expect(result.code).toMatch(/^F\d{6}$/);
    const saved = await row(result.id);
    expect(saved).toMatchObject({
      source: 'flow', external_id: data.id, terminal_id: null, seller_id: null, card_number: null, status: 'open',
      branch_id: a.branch1.id, fulfillment: 'delivery', delivery_address: 'Rua das Flores, 10 - Centro', prepaid: true,
      customer_note: 'Portão azul', contact_name: 'Cliente do Flow', contact_phone: '41999990000', code: result.code,
    });
    expect([saved.subtotal, saved.discount_total, saved.total].map(Number)).toEqual([24.5, 2, 22.5]);
    expect(Number(saved.number)).toBe(Number(result.code.slice(1)));
    const items = (await ownerPool.query('SELECT line, product_id, quantity::float, unit_price::float, discount::float, total::float FROM quote_item WHERE quote_id = $1 ORDER BY line', [result.id])).rows;
    expect(items).toEqual([
      { line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 2, total: 18 },
      { line: 2, product_id: byCode.id, quantity: 1, unit_price: 4.5, discount: 0, total: 4.5 },
    ]);
    // Validade da filial (0 dias): até o fim do dia da loja.
    const sp = (value) => new Date(value).toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
    expect(sp(saved.expires_at.getTime() - 1)).toBe(sp(saved.quoted_at));
    expect(sp(saved.expires_at)).not.toBe(sp(saved.quoted_at));
    const customer = (await ownerPool.query('SELECT * FROM customer WHERE id = $1', [saved.customer_id])).rows[0];
    expect(customer).toMatchObject({
      economic_group_id: a.group.id, person_type: 'individual', document: data.customer.document, name: 'Cliente do Flow',
      phone: null, email: 'cliente@exemplo.com',
    });
    // O telefone do pedido entra na lista do cliente, sem virar principal (o campo da ficha fica vazio).
    expect((await ownerPool.query('SELECT number, is_primary FROM customer_phone WHERE customer_id = $1', [saved.customer_id])).rows)
      .toEqual([{ number: '41999990000', is_primary: false }]);

    // Chegou de novo: o mesmo orçamento, sem mexer. Outro pedido do mesmo CPF usa o mesmo cliente e o próximo número.
    expect(await create({ ...data, items: [{ barcode: product.barcode, quantity: '9' }] })).toEqual({ id: result.id, code: result.code, created: false });
    expect(Number((await row(result.id)).total)).toBe(22.5);
    const again = await create(order({ customer: { document: data.customer.document, name: 'Outro nome' } }));
    const second = await row(again.id);
    expect(second.customer_id).toBe(saved.customer_id);
    expect(Number(second.number)).toBe(Number(saved.number) + 1);
    expect(second.contact_phone).toBeNull();
    // Retirada: o endereço que vier fica de fora; sem preço do Flow, sem desconto.
    const pickup = await create(order({ delivery_address: 'Rua X', items: [{ barcode: product.barcode, quantity: '1' }] }));
    expect(await row(pickup.id)).toMatchObject({ fulfillment: 'pickup', delivery_address: null, prepaid: false });
    expect(Number((await row(pickup.id)).discount_total)).toBe(0);
    // Preço do Flow maior que o da loja: vale o da loja.
    const higher = await create(order({ items: [{ barcode: product.barcode, quantity: '1', unit_price: '15' }] }));
    expect(Number((await row(higher.id)).total)).toBe(10);
  });

  it('documento inválido ou sem nome: fica só o contato; CNPJ vira empresa', async () => {
    const invalid = await create(order({ customer: { document: '12345678900', name: 'Sem cadastro', phone: '4133334444' } }));
    expect(await row(invalid.id)).toMatchObject({ customer_id: null, contact_name: 'Sem cadastro', contact_phone: '4133334444' });
    const nameless = await create(order({ customer: { document: cpf() } }));
    expect(await row(nameless.id)).toMatchObject({ customer_id: null, contact_name: null });
    const noCustomer = await create(order({ customer: undefined }));
    expect((await row(noCustomer.id)).customer_id).toBeNull();
    const company = await create(order({ customer: { document: '11.222.333/0001-81', name: 'Empresa Cliente' } }));
    const companyRow = (await ownerPool.query('SELECT person_type, document FROM customer WHERE id = $1', [(await row(company.id)).customer_id])).rows[0];
    expect(companyRow).toEqual({ person_type: 'company', document: '11222333000181' });
  });

  it('telefone inválido fica de fora; sem "prepaid" é a pagar; número e validade são da loja', async () => {
    const data = order({ prepaid: undefined, customer: { document: cpf(), name: 'Telefone curto', phone: '123' } });
    const created = await create(data);
    const saved = await row(created.id);
    expect(saved).toMatchObject({ contact_phone: null, prepaid: false });
    expect((await ownerPool.query('SELECT phone FROM customer WHERE id = $1', [saved.customer_id])).rows[0].phone).toBeNull();
    // Outra loja tem a própria numeração e a própria validade.
    const before = (await ownerPool.query("SELECT count(*)::int AS n FROM quote WHERE source = 'flow' AND branch_id = $1", [a.branch2.id])).rows[0].n;
    await ownerPool.query('UPDATE branch SET quote_validity_days = 2 WHERE id = $1', [a.branch2.id]);
    try {
      await ownerPool.query("UPDATE product_branch_status SET status = 'active' WHERE product_id = $1 AND branch_id = $2", [product.id, a.branch2.id]);
      const other = await create(order(), a.branch2.id);
      const otherRow = await row(other.id);
      expect(Number(otherRow.number)).toBe(before + 1);
      const sp = (value) => new Date(value).toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
      const days = Math.round((Date.parse(sp(otherRow.expires_at)) - Date.parse(sp(otherRow.quoted_at))) / 86400000);
      expect(days).toBe(3);
    } finally {
      await ownerPool.query('UPDATE branch SET quote_validity_days = 0 WHERE id = $1', [a.branch2.id]);
    }
  });

  it('código de barras, código do produto e CPF de outro grupo não se misturam', async () => {
    // O grupo B tem produto com o mesmo código de barras e o mesmo código interno do produto do grupo A.
    const theirs = await asUser(b.admin, async (c) => {
      const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto B ${tag()}`, barcode: product.barcode })]);
      await c.query('SELECT app.set_product_price($1, NULL, 99, NULL)', [rows[0].id]);
      return rows[0].id;
    }).catch(() => null);
    const sameCode = (await ownerPool.query(
      'SELECT pa.id AS mine FROM product pa JOIN product pb ON pb.code = pa.code AND pb.economic_group_id = $2 WHERE pa.economic_group_id = $1 AND pa.id = ANY($3::uuid[]) LIMIT 1',
      [a.group.id, b.group.id, [product.id, byCode.id]],
    )).rows[0];
    if (theirs) {
      const viaBarcode = await create(order({ items: [{ barcode: product.barcode, quantity: '1' }] }));
      expect((await ownerPool.query('SELECT product_id FROM quote_item WHERE quote_id = $1', [viaBarcode.id])).rows[0].product_id).toBe(product.id);
    }
    expect(sameCode).toBeDefined();
    const mineCode = (await ownerPool.query('SELECT code FROM product WHERE id = $1', [sameCode.mine])).rows[0].code;
    const viaCode = await create(order({ items: [{ product_code: String(mineCode), quantity: '1' }] }));
    expect((await ownerPool.query('SELECT product_id FROM quote_item WHERE quote_id = $1', [viaCode.id])).rows[0].product_id).toBe(sameCode.mine);
    // Cliente com o mesmo CPF no outro grupo: aqui entra um cliente novo, deste grupo.
    const document = cpf();
    const foreign = await asUser(b.admin, async (c) => (await c.query('SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({ personType: 'individual', document, name: 'Cliente B' })])).rows[0].id);
    const created = await create(order({ customer: { document, name: 'Cliente A' } }));
    const buyer = (await row(created.id)).customer_id;
    expect(buyer).not.toBe(foreign);
    expect((await ownerPool.query('SELECT economic_group_id FROM customer WHERE id = $1', [buyer])).rows[0].economic_group_id).toBe(a.group.id);
  });

  it('pedido fora do formato, produto que a loja não vende e sem preço não entram', async () => {
    const bad = [
      order({ id: undefined }), order({ id: 12 }), order({ fulfillment: 'mail' }), order({ fulfillment: undefined }),
      order({ prepaid: 'sim' }), order({ items: [] }), order({ items: 'x' }),
      order({ items: Array.from({ length: 1000 }, () => ({ barcode: product.barcode, quantity: '1' })) }),
      order({ items: [{ barcode: product.barcode, quantity: '0' }] }), order({ items: [{ barcode: product.barcode, quantity: '-1' }] }),
      order({ items: [{ barcode: product.barcode, quantity: '1.0001' }] }), order({ items: [{ barcode: product.barcode, quantity: 'dois' }] }),
      order({ items: [{ barcode: product.barcode, quantity: '1', unit_price: '9.999' }] }), order({ items: [{ quantity: '1' }] }),
      order({ items: ['x'] }), order({ id: 'com espaço' }), order({ id: 'x'.repeat(101) }),
      order({ fulfillment: 'delivery' }), order({ fulfillment: 'delivery', delivery_address: '   ' }),
    ];
    for (const data of bad) await expect(create(data)).rejects.toSatisfy(hasCode('FA662'));
    await expect(create(order({ note: 'x'.repeat(501) }))).rejects.toSatisfy(hasCode('FA662'));
    for (const items of [
      [{ barcode: '7890000000000', quantity: '1' }], [{ barcode: otherGroupBarcode, quantity: '1' }],
      [{ barcode: inactive.barcode, quantity: '1' }], [{ product_code: String(inactive.code), quantity: '1' }],
      [{ product_code: '0', quantity: '1' }], [{ product_code: 'abc', quantity: '1' }],
      [{ barcode: product.barcode, quantity: '1' }, { barcode: '7890000000000', quantity: '1' }],
    ]) {
      await expect(create(order({ items }))).rejects.toSatisfy(hasCode('FA663'));
    }
    await expect(create(order({ items: [{ barcode: noPrice.barcode, quantity: '1' }] }))).rejects.toSatisfy(hasCode('FA664'));
    // Nada ficou gravado pelos recusados.
    const count = (await ownerPool.query("SELECT count(*)::int AS n FROM quote WHERE source = 'flow' AND branch_id = $1 AND total = 0", [a.branch1.id])).rows[0].n;
    expect(count).toBe(0);
  });

  it('só a rotina do Flow cria e cancela; filial de outro grupo não existe para o pedido', async () => {
    await expect(create(order(), a.branch1.id, 'mail')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, (c) => c.query('SELECT app.flow_create_quote($1, $2::jsonb)', [a.branch1.id, JSON.stringify(order())])))
      .rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, (c) => c.query("SELECT app.flow_cancel_quote($1, 'x')", [a.branch1.id]))).rejects.toSatisfy(hasCode('FA002'));
    await expect(create(order(), '019a0000-0000-7000-8000-0000000000ff')).rejects.toSatisfy(hasCode('FA006'));
    // Produto do grupo A na filial do grupo B: não é vendido lá.
    await expect(create(order({ items: [{ barcode: byCode.barcode, quantity: '1' }] }), b.branch1.id)).rejects.toSatisfy(hasCode('FA663'));
    // Usuário logado com a rotina marcada também não passa.
    await expect(run(async (c) => {
      await setUser(c, a.admin.id);
      await c.query("SELECT set_config('app.worker', 'flow', true)");
    }, (c) => c.query('SELECT app.flow_create_quote($1, $2::jsonb)', [a.branch1.id, JSON.stringify(order())]))).rejects.toSatisfy(hasCode('FA002'));
    // O mesmo número de pedido em outro grupo é outro pedido.
    const same = order();
    const mine = await create(same);
    const theirs = await create({ ...same, items: [{ barcode: otherGroupBarcode, quantity: '1' }] }, b.branch1.id);
    expect(theirs.id).not.toBe(mine.id);
    expect(theirs.created).toBe(true);
  });
});

describe('pedido do Flow no caixa', () => {
  it('o caixa acha pelo código F, com a entrega e o pagamento; outra loja não acha', async () => {
    const data = order({ fulfillment: 'delivery', delivery_address: 'Rua A, 1', prepaid: true, note: 'Troco para 50' });
    const created = await create(data);
    // Antes de separado, o caixa não puxa nem vê na lista.
    await expect(lookup(created.code)).rejects.toSatisfy(hasCode('FA719'));
    await separate(created.id);
    const found = await lookup(` ${created.code.toLowerCase()} `);
    expect(found).toMatchObject({
      id: created.id, code: created.code, seller_id: null, card_number: null, source: 'flow', fulfillment: 'delivery',
      delivery_address: 'Rua A, 1', prepaid: true, customer_note: 'Troco para 50', contact_name: 'Cliente do Flow',
      contact_phone: '41999990000',
    });
    expect(found.items).toEqual([{ line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 2, total: 18, release: null, zero_stock_release: null }]);
    await expect(lookup(created.code, a.terminal2)).rejects.toSatisfy(hasCode('FA885'));
    const list = (await asTerminal(async (c) => (await c.query('SELECT app.pdv_open_quotes() AS l')).rows[0].l));
    expect(list.find((q) => q.id === created.id)).toMatchObject({
      code: created.code, seller_name: null, customer_name: 'Cliente do Flow', source: 'flow', fulfillment: 'delivery', prepaid: true, item_count: 1,
    });
    const nameless = await create(order({ customer: { name: 'Só contato', document: '1' } }));
    expect(list.find((q) => q.id === nameless.id)).toBeUndefined();
    await separate(nameless.id);
    const relisted = (await asTerminal(async (c) => (await c.query('SELECT app.pdv_open_quotes() AS l')).rows[0].l));
    expect(relisted.find((q) => q.id === nameless.id)).toMatchObject({ customer_name: 'Só contato', source: 'flow' });
    // Do PDV continua com a origem pdv.
    const pdvQuote = relisted.find((q) => q.source === 'pdv');
    if (pdvQuote) expect(pdvQuote.code).toMatch(/^O/);
  });

  it('a venda fecha o orçamento do Flow; o cancelamento só pega o aberto', async () => {
    const session = uuidV7();
    const push = (entries) => asTerminal(async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(
      entries.map(([kind, payload], index) => ({ id: uuidV7(), sequence: Date.now() + index, kind, payload })),
    )])).rows[0].r.results);
    await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
    const sold = await create(order({ items: [{ barcode: product.barcode, quantity: '1' }] }));
    const sale = {
      id: uuidV7(), number: 900000 + randomInt(90000), cash_session_id: session, operator_id: operator.id, customer_id: null,
      seller_id: null, quote_id: sold.id, sold_at: iso(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10, quote_id: sold.id }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 10 }], subtotal: 10, discount_total: 0, total: 10,
    };
    expect((await push([['sale', sale]])).map((r) => [r.status, r.code])).toEqual([['applied', null]]);
    expect(await row(sold.id)).toMatchObject({ status: 'converted', converted_sale_id: sale.id });
    await expect(lookup(sold.code)).rejects.toSatisfy(hasCode('FA886'));
    expect(await cancel((await row(sold.id)).external_id)).toBe('converted');
    expect((await row(sold.id)).status).toBe('converted');

    const open = await create(order());
    const externalId = (await row(open.id)).external_id;
    expect(await cancel(externalId, a.branch2.id)).toBe('not_found');
    expect((await row(open.id)).status).toBe('open');
    expect(await cancel(externalId)).toBe('cancelled');
    expect((await row(open.id)).status).toBe('cancelled');
    expect(await cancel(externalId)).toBe('cancelled');
    await expect(lookup(open.code)).rejects.toSatisfy(hasCode('FA885'));
    expect(await cancel('nunca-existiu')).toBe('not_found');
    // Vencido: não cancela, conta que venceu.
    const old = await create(order());
    await ownerPool.query('ALTER TABLE quote DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query("UPDATE quote SET quoted_at = now() - interval '3 days', expires_at = now() - interval '1 day' WHERE id = $1", [old.id]);
    } finally {
      await ownerPool.query('ALTER TABLE quote ENABLE TRIGGER block_immutable_columns');
    }
    expect(await cancel((await row(old.id)).external_id)).toBe('expired');
    expect((await row(old.id)).status).toBe('open');
  });

  it('retaguarda: lista e detalhe com a origem, sem terminal nem vendedor', async () => {
    const created = await create(order({ fulfillment: 'delivery', delivery_address: 'Rua B, 2' }));
    const listed = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.list_quotes($1, NULL, NULL, NULL)', [a.branch1.id])).rows);
    expect(listed.find((r) => r.id === created.id)).toMatchObject({
      code: created.code, terminal_name: null, seller_name: null, customer_name: 'Cliente do Flow', source: 'flow', fulfillment: 'delivery', status: 'open',
    });
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.quote_detail($1) AS d', [created.id])).rows[0].d);
    expect(detail).toMatchObject({
      source: 'flow', external_id: (await row(created.id)).external_id, fulfillment: 'delivery', delivery_address: 'Rua B, 2',
      prepaid: false, contact_phone: '41999990000', terminal_name: null, seller_name: null,
      items: [expect.objectContaining({ product_id: product.id, quantity: 2 })],
    });
    expect(await asUser(b.admin, async (c) => (await c.query('SELECT * FROM app.list_quotes()')).rows.filter((r) => r.id === created.id))).toEqual([]);
  });

  it('o orçamento do PDV continua exigindo terminal e vendedor e não leva dados do Flow', async () => {
    const created = await create(order());
    const base = (await row(created.id));
    const attempt = (fields) => ownerPool.query(
      `INSERT INTO quote (economic_group_id, branch_id, terminal_id, number, code, seller_id, quoted_at, expires_at, subtotal, discount_total, total, source, external_id, fulfillment)
       VALUES ($1, $2, $3, $4, $5, $6, now(), now() + interval '1 day', 0, 0, 0, $7, $8, $9)`,
      [a.group.id, a.branch1.id, fields.terminal ?? null, randomInt(1, 1e9), fields.code, fields.seller ?? null, fields.source, fields.external ?? null, fields.fulfillment ?? null],
    );
    await expect(attempt({ code: 'O1-000001', source: 'pdv' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'O1-000001', source: 'pdv', terminal: a.terminal1.id, seller: operator.id, external: 'x' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'F000001', source: 'pdv', terminal: a.terminal1.id, seller: operator.id })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'F999999', source: 'flow', terminal: a.terminal1.id, external: 'y', fulfillment: 'pickup' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'O1-999999', source: 'flow', external: 'y', fulfillment: 'pickup' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'F999998', source: 'flow', fulfillment: 'pickup' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'F999997', source: 'flow', external: 'z' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'F999996', source: 'outro', external: 'z', fulfillment: 'pickup' })).rejects.toSatisfy(hasCode('FA662'));
    await expect(attempt({ code: 'X1', source: 'flow', external: 'z', fulfillment: 'pickup' })).rejects.toSatisfy(hasCode('FA883'));
    await expect(ownerPool.query('UPDATE quote SET prepaid = true WHERE id = $1', [created.id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(ownerPool.query("UPDATE quote SET external_id = 'outro' WHERE id = $1", [created.id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(ownerPool.query("UPDATE quote SET delivery_address = 'Rua Z' WHERE id = $1", [created.id])).rejects.toSatisfy(hasCode('FA104'));
    expect(base.source).toBe('flow');
  });
});
