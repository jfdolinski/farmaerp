import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setTerminal, setUser } from './helpers.mjs';

// Tipo do produto (T1): revenda, consumo interno, brinde, imobilizado e serviço. A entrada pela nota,
// o estoque, a venda e as listas seguem o tipo; o tipo trava na primeira movimentação.
let a;
let operator;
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
function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}

async function committed(setup, fn) {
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
const asUser = (user, fn) => committed((c) => setUser(c, user.id), fn);
const asFlow = (fn) => committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"), fn);
let sequence = 0;
const push = (entries) => committed((c) => setTerminal(c, a.terminal1.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);

/** Produto do tipo pedido, com preço da rede R$ 10. */
async function product(kind) {
  const barcode = gtin();
  return asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: `Produto ${kind ?? 'padrão'} ${tag()}`, barcode, ...(kind ? { kind } : {}) }),
    ]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id, barcode };
  });
}
const kindOf = async (p) => (await ownerPool.query('SELECT kind FROM product WHERE id = $1', [p.id])).rows[0].kind;
const balance = async (p) => Number((await ownerPool.query(
  'SELECT COALESCE(sum(quantity), 0) AS q FROM stock_balance WHERE product_id = $1 AND deleted_at IS NULL', [p.id],
)).rows[0].q);
const movements = async (p) => Number((await ownerPool.query('SELECT count(*) AS n FROM stock_movement WHERE product_id = $1', [p.id])).rows[0].n);
const setKind = (p, kind) => asUser(a.admin, (c) => c.query('SELECT app.update_product($1, $2::jsonb)', [p.id, JSON.stringify({ displayName: 'Alterado', kind })]));
const adjust = (p, quantity = 5) => asUser(a.admin, (c) => c.query('SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
  productLookup: p.barcode, branchId: a.branch1.id, direction: 'in', quantity, reason: 'Teste',
})]));

/** Nota de compra importada; items: [{ barcode, quantity, price, pmc }]. Devolve o id. */
async function invoice(items) {
  return asUser(a.admin, async (c) => {
    const emitter = branchCnpj(randomRoot(), 1);
    const number = randomInt(1, 999_999_999);
    const xml = `<nfeProc>${tag()}</nfeProc>`;
    const total = items.reduce((sum, item) => sum + item.quantity * item.price, 0).toFixed(2);
    const today = new Date().toISOString().slice(0, 10);
    return (await c.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
      protocolNumber: '135260000000001', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
      emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DO TIPO LTDA', state: 'SP' },
      totals: { products: total, invoice: total },
      items: items.map((item, index) => ({
        number: index + 1, supplierCode: `P${index + 1}`, barcode: item.barcode, description: `ITEM ${index + 1}`, ncm: '30049099', cfop: '6102',
        unit: 'UN', quantity: item.quantity.toFixed(4), unitPrice: String(item.price), productsValue: (item.quantity * item.price).toFixed(2), batches: item.batches ?? [],
        ...(item.pmc ? { pmc: String(item.pmc) } : {}),
      })),
    }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
  });
}
const post = (id) => asUser(a.admin, (c) => postInvoice(c, id));
const itemsOf = async (id) => (await ownerPool.query('SELECT id, product_id FROM purchase_invoice_item WHERE invoice_id = $1 ORDER BY item_number', [id])).rows;

let saleNumber = 700000 + randomInt(90000);
function sale(product, price = 10) {
  saleNumber += 1;
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: price, discount: 0, total: price }],
    payments: [{ id: uuidV7(), method: 'cash', amount: price }], subtotal: price, discount_total: 0, total: price,
  };
}
const alertsOf = async (saleId) => (await ownerPool.query('SELECT kind, detail FROM sale_alert WHERE sale_id = $1 ORDER BY kind', [saleId])).rows;

beforeAll(async () => {
  ({ a } = await createFixtures());
  await asUser(a.admin, (c) => c.query("SELECT app.set_branch_location($1, 'SP', NULL)", [a.branch1.id]));
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  const [opened] = await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened.status).toBe('applied');
});
afterAll(closePools);

describe('tipo do produto', () => {
  it('cadastro: revenda por padrão, o tipo escolhido, tipo inválido recusado; a alteração sem tipo mantém o atual', async () => {
    expect(await kindOf(await product())).toBe('resale');
    const gift = await product('gift');
    expect(await kindOf(gift)).toBe('gift');
    await asUser(a.admin, (c) => c.query('SELECT app.update_product($1, $2::jsonb)', [gift.id, JSON.stringify({ displayName: 'Sem tipo' })]));
    expect(await kindOf(gift)).toBe('gift');
    await expect(product('sale')).rejects.toSatisfy(hasCode('FA693'));
    await expect(setKind(gift, 'outro')).rejects.toSatisfy(hasCode('FA693'));
  });

  it('o tipo muda até a primeira movimentação e depois trava', async () => {
    const p = await product();
    await setKind(p, 'fixed_asset');
    await setKind(p, 'resale');
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT app.product_kind_locked($1) AS l', [p.id])).rows[0].l)).toBe(false);
    await adjust(p);
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT app.product_kind_locked($1) AS l', [p.id])).rows[0].l)).toBe(true);
    await expect(setKind(p, 'gift')).rejects.toSatisfy(hasCode('FA690'));
    // Mudar o resto do cadastro continua livre (o tipo igual não trava).
    await setKind(p, 'resale');
    expect(await kindOf(p)).toBe('resale');
  });

  it('nota de compra: consumo e brinde ficam com o custo, sem estoque nem PMC; imobilizado soma estoque; o tipo trava', async () => {
    const internal = await product('internal_use');
    const gift = await product('gift');
    const asset = await product('fixed_asset');
    const resale = await product('resale');
    const plain = await product('resale');
    // O brinde controla lote na filial e a nota traz o lote: mesmo assim não cria lote nem estoque.
    await ownerPool.query('UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2', [gift.id, a.branch1.id]);
    const id = await invoice([
      { barcode: internal.barcode, quantity: 3, price: 4 },
      { barcode: gift.barcode, quantity: 2, price: 1.5, pmc: 20, batches: [{ number: 'BR1', quantity: '2', expiresOn: '2029-01-31' }] },
      { barcode: asset.barcode, quantity: 1, price: 900 },
      { barcode: resale.barcode, quantity: 6, price: 5, pmc: 30 },
      { barcode: plain.barcode, quantity: 2, price: 6 },
    ]);
    await post(id);
    expect((await ownerPool.query('SELECT status FROM purchase_invoice WHERE id = $1', [id])).rows[0].status).toBe('posted');
    for (const p of [internal, gift]) {
      expect([await balance(p), await movements(p)]).toEqual([0, 0]);
      const cost = (await ownerPool.query('SELECT average_cost, stock_before, entry_quantity FROM product_cost WHERE product_id = $1', [p.id])).rows;
      expect(cost).toHaveLength(1);
      expect(Number(cost[0].stock_before)).toBe(0);
      await expect(setKind(p, 'resale')).rejects.toSatisfy(hasCode('FA690'));
    }
    expect(Number((await ownerPool.query('SELECT count(*) AS n FROM product_batch WHERE product_id = $1', [gift.id])).rows[0].n)).toBe(0);
    expect(await balance(asset)).toBe(1);
    expect(await balance(resale)).toBe(6);
    const pmcs = async (p) => Number((await ownerPool.query('SELECT count(*) AS n FROM product_pmc WHERE product_id = $1', [p.id])).rows[0].n);
    expect([await pmcs(gift), await pmcs(resale)]).toEqual([0, 1]);
    // Sugestão de preço: só a revenda (sem PMC, que fica de fora como sempre).
    const screen = await asUser(a.admin, async (c) => (await c.query('SELECT app.purchase_price_update($1) AS s', [id])).rows[0].s);
    expect(JSON.stringify(screen)).toContain(plain.id);
    for (const p of [internal, gift, asset]) expect(JSON.stringify(screen)).not.toContain(p.id);
    // Estorno da nota: o custo volta e o estoque continua zerado.
    await asUser(a.admin, (c) => c.query("SELECT app.reverse_purchase_invoice($1, 'Teste do tipo')", [id]));
    expect([await balance(internal), await movements(internal), await balance(asset)]).toEqual([0, 0, 0]);
    expect(Number((await ownerPool.query('SELECT count(*) AS n FROM product_cost WHERE product_id = $1 AND reversal_of IS NOT NULL', [internal.id])).rows[0].n)).toBe(1);
  });

  it('serviço: a nota importada não liga o item ao serviço; a ligação à mão e o lançamento recusam', async () => {
    const service = await product('service');
    const id = await invoice([{ barcode: service.barcode, quantity: 1, price: 10 }]);
    const [item] = await itemsOf(id);
    expect(item.product_id).toBeNull();
    await expect(asUser(a.admin, (c) => c.query('SELECT app.link_purchase_item($1, $2)', [item.id, service.id]))).rejects.toSatisfy(hasCode('FA692'));
    // Mesmo que o item já estivesse ligado antes de o produto virar serviço, o lançamento recusa.
    const resale = await product();
    const other = await invoice([{ barcode: resale.barcode, quantity: 1, price: 10 }]);
    await ownerPool.query("UPDATE product SET kind = 'service' WHERE id = $1", [resale.id]);
    await expect(asUser(a.admin, async (c) => {
      await c.query('SELECT app.submit_purchase_checkin($1, $2::jsonb)', [other, JSON.stringify((await itemsOf(other)).map((i) => ({ item_id: i.id, stock_quantity: 1 })))]);
      await c.query('SELECT app.post_purchase_invoice($1)', [other]);
    })).rejects.toSatisfy(hasCode('FA692'));
  });

  it('estoque à mão e inventário recusam os tipos sem estoque', async () => {
    for (const kind of ['internal_use', 'gift', 'service']) {
      await expect(adjust(await product(kind))).rejects.toSatisfy(hasCode('FA691'));
    }
    const asset = await product('fixed_asset');
    await adjust(asset, 2);
    expect(await balance(asset)).toBe(2);
    const service = await product('service');
    const countId = await asUser(a.admin, async (c) => (await c.query("SELECT app.create_stock_count($1, now() - interval '1 hour', NULL) AS id", [a.branch2.id])).rows[0].id);
    await expect(asUser(a.admin, (c) => c.query('SELECT app.stock_count_set_item($1, $2, NULL, NULL, 1)', [countId, service.barcode])))
      .rejects.toSatisfy(hasCode('FA691'));
  });

  it('venda: serviço sai sem estoque nem alerta de estoque; brinde vendido fica com o alerta do tipo; revenda baixa o estoque', async () => {
    const service = await product('service');
    const gift = await product('gift');
    const resale = await product();
    const sales = [sale(service), sale(gift), sale(resale)];
    expect((await push(sales.map((s) => ['sale', s]))).map((r) => r.status)).toEqual(['applied', 'applied', 'applied']);
    expect([await movements(service), await movements(gift), await movements(resale)]).toEqual([0, 0, 1]);
    expect(await alertsOf(sales[0].id)).toEqual([]);
    expect(await alertsOf(sales[1].id)).toEqual([{ kind: 'product_kind', detail: { kind: 'gift' } }]);
    const audit = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_audit($1) AS a', [sales[1].id])).rows[0].a);
    expect(audit.find((e) => e.kind === 'alert').data).toEqual({ alert: 'product_kind', line: 1, detail: { kind: 'gift' } });
    expect((await alertsOf(sales[2].id)).map((x) => x.kind)).toEqual(['negative_stock']);
    // A venda trava o tipo do serviço.
    await expect(setKind(service, 'resale')).rejects.toSatisfy(hasCode('FA690'));
  });

  it('o caixa recebe o tipo do produto', async () => {
    const service = await product('service');
    const resale = await product();
    const data = async (p) => (await ownerPool.query('SELECT data FROM app.pdv_product_data($1, $2)', [a.branch1.id, [p.id]])).rows[0].data;
    expect((await data(service)).kind).toBe('service');
    expect((await data(resale)).kind).toBe('resale');
  });

  it('busca da retaguarda mostra e filtra o tipo; a lista do Flow só leva revenda', async () => {
    const gift = await product('gift');
    const resale = await product();
    const search = (kind) => asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.search_products($1, 200, false, $2)', ['Produto', kind])).rows);
    const gifts = await search('gift');
    expect(gifts.map((r) => r.id)).toContain(gift.id);
    expect(gifts.every((r) => r.kind === 'gift')).toBe(true);
    expect((await search(null)).find((r) => r.id === resale.id).kind).toBe('resale');
    const flow = (await asFlow(async (c) => (await c.query('SELECT name FROM app.flow_products($1, NULL, 1001)', [a.branch1.id])).rows)).map((r) => r.name);
    expect(flow.some((n) => n.startsWith('Produto gift'))).toBe(false);
    expect(flow.some((n) => n.startsWith('Produto padrão'))).toBe(true);
  });
});
