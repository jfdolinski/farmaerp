import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Etapa 9 (9F-3b): busca dos pedidos do Flow por filial, pedido aplicado como orçamento (ou
// recusado com o motivo), confirmação repetida sem duplicar e a situação da entrega contada pelo Flow.
let a;
let b;
let product;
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
const asWorker = (fn) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"), fn);
let sequence = 0;
const push = (entries) => run((c) => setTerminal(c, a.terminal1.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);

const setKey = (branch) => asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [branch.id, randomBytes(48), 'flw_loja1']));
const keyRow = async (branch) => (await ownerPool.query('SELECT * FROM branch_flow_key WHERE branch_id = $1 AND deleted_at IS NULL', [branch.id])).rows[0];
const claim = async (branch) =>
  (await asWorker(async (c) => (await c.query('SELECT * FROM app.flow_order_claim(100)')).rows)).filter((r) => r.out_branch_id === branch.id);
const pollResult = (branch, outcome, error = null) =>
  asWorker((c) => c.query('SELECT app.flow_poll_result($1, $2, $3)', [branch.id, outcome, error]));
const apply = (order, branch = a.branch1) =>
  asWorker(async (c) => (await c.query('SELECT app.flow_order_apply($1, $2::jsonb) AS r', [branch.id, JSON.stringify(order)])).rows[0].r);
const receipts = async (externalId) =>
  (await ownerPool.query('SELECT * FROM flow_order_receipt WHERE external_id = $1 ORDER BY order_status', [externalId])).rows;
const quoteOf = async (externalId) => (await ownerPool.query("SELECT * FROM quote WHERE source = 'flow' AND external_id = $1", [externalId])).rows[0];
const order = (overrides = {}) => ({
  id: `PED-${tag()}`, status: 'new', fulfillment: 'pickup', prepaid: false, note: null,
  customer: { name: 'Cliente Exemplo', document: null, phone: '41988880000', email: null },
  items: [{ barcode: product.barcode, product_code: null, quantity: '1', unit_price: '10.00' }],
  ...overrides,
});
const deliveryStatus = (branch, id, status, at) =>
  asWorker(async (c) => (await c.query('SELECT app.flow_delivery_status($1, $2, $3, $4, NULL) AS r', [branch.id, id, status, at])).rows[0].r);
/** Entrega de venda do balcão já enviada ao Flow. */
async function sentDelivery() {
  const sold = {
    id: uuidV7(), number: 700000 + randomInt(90000), cash_session_id: session, operator_id: operator.id, customer_id: null,
    seller_id: null, quote_id: null, sold_at: iso(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 10 }], subtotal: 10, discount_total: 0, total: 10,
  };
  await push([['sale', sold], ['sale_delivery', { sale_id: sold.id, address: 'Rua das Flores, 10 - Centro' }]]);
  const { id } = (await ownerPool.query('SELECT id FROM sale_delivery WHERE sale_id = $1', [sold.id])).rows[0];
  await ownerPool.query("UPDATE sale_delivery SET status = 'sent', external_id = $2, sent_at = now() WHERE id = $1", [id, `FE-${tag()}`]);
  return { id, saleId: sold.id };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const barcode = gtin();
  product = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Dipirona ${tag()}`, barcode })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id, barcode };
  });
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
  await setKey(a.branch1);
});
afterAll(closePools);

describe('rotina do Flow', () => {
  it('só a rotina do Flow busca, aplica, grava a busca e os avisos', async () => {
    const calls = [
      ['SELECT * FROM app.flow_order_claim(10)', []],
      ['SELECT app.flow_order_apply($1, $2::jsonb)', [a.branch1.id, JSON.stringify(order())]],
      ["SELECT app.flow_poll_result($1, 'ok', NULL)", [a.branch1.id]],
      ['SELECT * FROM app.flow_branch_key($1)', [a.branch1.id]],
      ['SELECT app.flow_order_request($1)', [a.branch1.id]],
      ["SELECT app.flow_delivery_status($1, $2, 'delivered', now(), NULL)", [a.branch1.id, uuidV7()]],
    ];
    for (const [sql, params] of calls) {
      await expect(asUser(a.admin, (c) => c.query(sql, params))).rejects.toSatisfy(hasCode('FA002'));
      await expect(run((c) => c.query("SELECT set_config('app.worker', 'catalog', true)"), (c) => c.query(sql, params)))
        .rejects.toSatisfy(hasCode('FA002'));
    }
  });
});

describe('busca dos pedidos por filial', () => {
  it('reserva a filial com chave quando é a vez; a próxima vez fica para 2 minutos; o aviso antecipa', async () => {
    const [row] = await claim(a.branch1);
    expect(row.out_key).toBeInstanceOf(Buffer);
    const claimed = await keyRow(a.branch1);
    expect(claimed.orders_locked_until.getTime()).toBeGreaterThan(Date.now() + 4 * 60_000);
    expect(claimed.orders_due_at.getTime()).toBeGreaterThan(Date.now() + 60_000);
    expect(claimed.orders_due_at.getTime()).toBeLessThan(Date.now() + 3 * 60_000);
    // Reservada: não sai de novo; sem chave, a outra filial nunca sai.
    await asWorker((c) => c.query('SELECT app.flow_order_request($1)', [a.branch1.id]));
    expect(await claim(a.branch1)).toEqual([]);
    expect(await claim(a.branch2)).toEqual([]);

    await pollResult(a.branch1, 'ok');
    const done = await keyRow(a.branch1);
    expect(done.orders_locked_until).toBeNull();
    expect(done.orders_polled_at).not.toBeNull();
    expect(done.orders_error).toBeNull();
    // O aviso order.created já tinha antecipado a vez: sai de novo agora.
    expect(await claim(a.branch1)).toHaveLength(1);
    await pollResult(a.branch1, 'retry', 'HTTP 503');
    const failed = await keyRow(a.branch1);
    expect(failed).toMatchObject({ orders_error: 'HTTP 503', orders_locked_until: null });
    expect(failed.orders_polled_at).toEqual(done.orders_polled_at);
    // Fora da vez: não sai; o aviso traz para agora.
    expect(await claim(a.branch1)).toEqual([]);
    await asWorker((c) => c.query('SELECT app.flow_order_request($1)', [a.branch1.id]));
    expect(await claim(a.branch1)).toHaveLength(1);
    await pollResult(a.branch1, 'ok');
    expect((await keyRow(a.branch1)).orders_error).toBeNull();
  });

  it('chave recusada pausa a filial por 6 horas; a tela mostra a busca', async () => {
    await setKey(a.branch2);
    expect(await claim(a.branch2)).toHaveLength(1);
    await pollResult(a.branch2, 'unauthorized', 'HTTP 401 BAD_KEY');
    const refused = await keyRow(a.branch2);
    expect(refused.refused_until.getTime()).toBeGreaterThan(Date.now() + 5.9 * 3600_000);
    expect(refused.orders_error).toBe('HTTP 401 BAD_KEY');
    await asWorker((c) => c.query('SELECT app.flow_order_request($1)', [a.branch2.id]));
    expect(await claim(a.branch2)).toEqual([]);
    const screen = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows);
    expect(screen.find((r) => r.branch_id === a.branch2.id)).toMatchObject({ orders_error: 'HTTP 401 BAD_KEY', orders_polled_at: null });
    expect(screen.find((r) => r.branch_id === a.branch1.id).orders_polled_at).not.toBeNull();
    // Chave nova: busca de novo já, sem o erro antigo.
    await setKey(a.branch2);
    expect(await claim(a.branch2)).toHaveLength(1);
    await pollResult(a.branch2, 'ok');
  });

  it('resultado fora do formato não grava', async () => {
    for (const [outcome, error] of [['talvez', null], ['talvez', 'HTTP 500'], ['retry', null], ['retry', 'Erro com dados'], ['ok', 'HTTP 500']]) {
      await expect(pollResult(a.branch1, outcome, error)).rejects.toSatisfy(hasCode('FA673'));
    }
  });
});

describe('pedido aplicado como orçamento', () => {
  it('novo vira orçamento F; chegar de novo devolve o mesmo, sem duplicar', async () => {
    const data = order();
    const first = await apply(data);
    expect(first.result).toBe('created');
    expect(first.quote_code).toMatch(/^F\d{6}$/);
    expect(await apply(data)).toEqual(first);
    const quotes = (await ownerPool.query("SELECT count(*)::int AS n FROM quote WHERE external_id = $1", [data.id])).rows[0].n;
    expect(quotes).toBe(1);
    const [receipt] = await receipts(data.id);
    expect(receipt).toMatchObject({ branch_id: a.branch1.id, order_status: 'new', result: 'created', error_code: null, quote_id: (await quoteOf(data.id)).id });
    expect(await receipts(data.id)).toHaveLength(1);
  });

  it('pedido que não fecha fica recusado com o motivo; corrigido, vira orçamento', async () => {
    const unknown = order({ items: [{ barcode: gtin(), quantity: '1' }] });
    expect(await apply(unknown)).toEqual({ result: 'rejected', quote_code: null });
    expect((await receipts(unknown.id))[0]).toMatchObject({ result: 'rejected', error_code: 'FA663', error_detail: 'Item 1.', quote_id: null });
    expect(await quoteOf(unknown.id)).toBeUndefined();

    const badQuantity = order({ items: [{ barcode: product.barcode, quantity: 'dois' }] });
    expect((await apply(badQuantity)).result).toBe('rejected');
    expect((await receipts(badQuantity.id))[0]).toMatchObject({ error_code: 'FA662', error_detail: 'Item 1 fora do formato.' });

    // Observação maior que o orçamento aceita: recusa, sem derrubar a busca.
    const longNote = order({ note: 'x'.repeat(600) });
    expect((await apply(longNote)).result).toBe('rejected');
    expect((await receipts(longNote.id))[0]).toMatchObject({ error_code: 'FA662', error_detail: 'Pedido fora do formato.' });

    // O Flow manda de novo, agora com o produto certo: o mesmo registro vira criado.
    const fixed = await apply({ ...unknown, items: [{ barcode: product.barcode, quantity: '1' }] });
    expect(fixed.result).toBe('created');
    const [receipt] = await receipts(unknown.id);
    expect(receipt).toMatchObject({ result: 'created', error_code: null, error_detail: null, quote_id: (await quoteOf(unknown.id)).id });
  });

  it('cancelado cancela o orçamento aberto; já vendido responde already_sold; nunca recebido responde cancelled', async () => {
    const open = order();
    const created = await apply(open);
    expect(await apply({ ...open, status: 'cancelled' })).toEqual({ result: 'cancelled', quote_code: created.quote_code });
    expect((await quoteOf(open.id)).status).toBe('cancelled');
    expect((await receipts(open.id)).map((r) => [r.order_status, r.result])).toEqual([['cancelled', 'cancelled'], ['new', 'created']]);
    // Repetido: continua cancelado.
    expect(await apply({ ...open, status: 'cancelled' })).toEqual({ result: 'cancelled', quote_code: created.quote_code });

    expect(await apply(order({ status: 'cancelled' }))).toEqual({ result: 'cancelled', quote_code: null });

    const sold = order();
    const soldQuote = await apply(sold);
    const quote = await quoteOf(sold.id);
    const sale = {
      id: uuidV7(), number: 600000 + randomInt(90000), cash_session_id: session, operator_id: operator.id, customer_id: null,
      seller_id: null, quote_id: quote.id, sold_at: iso(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10, quote_id: quote.id }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 10 }], subtotal: 10, discount_total: 0, total: 10,
    };
    expect((await push([['sale', sale]])).map((r) => r.status)).toEqual(['applied']);
    expect(await apply({ ...sold, status: 'cancelled' })).toEqual({ result: 'already_sold', quote_code: soldQuote.quote_code });
    expect((await quoteOf(sold.id)).status).toBe('converted');
  });

  it('pedido sem número ou com situação desconhecida não é aplicado', async () => {
    for (const bad of [order({ id: 7 }), order({ id: '' }), order({ id: 'PED 1' }), order({ status: 'paid' }), order({ status: null })]) {
      await expect(apply(bad)).rejects.toSatisfy(hasCode('FA673'));
    }
    // Fora da rotina, nem o pedido fora do formato é olhado.
    await expect(asUser(a.admin, (c) => c.query('SELECT app.flow_order_apply($1, $2::jsonb)', [a.branch1.id, JSON.stringify(order({ status: 'paid' }))])))
      .rejects.toSatisfy(hasCode('FA002'));
    await expect(asWorker((c) => c.query('SELECT app.flow_order_apply($1, $2::jsonb)', [uuidV7(), JSON.stringify(order())])))
      .rejects.toSatisfy(hasCode('FA006'));
  });

  it('a retaguarda vê os recusados das filiais que configura', async () => {
    const refused = order({ items: [{ product_code: '999999999', quantity: '1' }] });
    await apply(refused);
    const mine = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.flow_order_rejections(7)')).rows);
    expect(mine.find((r) => r.external_id === refused.id)).toMatchObject({ branch_id: a.branch1.id, error_code: 'FA663', error_detail: 'Item 1.' });
    expect(mine.every((r) => r.error_code !== null)).toBe(true);
    expect(await asUser(b.admin, async (c) => (await c.query('SELECT * FROM app.flow_order_rejections(7)')).rows)).toEqual([]);
    expect(await asUser(operator, async (c) => (await c.query('SELECT * FROM app.flow_order_rejections(7)')).rows)).toEqual([]);
    // A aplicação não lê a tabela.
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM flow_order_receipt')).rows[0].n)).toBe(0);
    // Recusado há mais tempo que o pedido: fica de fora.
    await ownerPool.query("UPDATE flow_order_receipt SET received_at = now() - interval '8 days' WHERE external_id = $1", [refused.id]);
    const later = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.flow_order_rejections(7)')).rows);
    expect(later.find((r) => r.external_id === refused.id)).toBeUndefined();
  });
});

describe('situação da entrega contada pelo Flow', () => {
  it('grava na entrega enviada; aviso antigo não volta a situação; aparece na venda', async () => {
    const d = await sentDelivery();
    const t0 = new Date(Date.now() - 60_000);
    const t1 = new Date(Date.now() - 30_000);
    expect(await deliveryStatus(a.branch1, d.id, 'out_for_delivery', t1)).toBe(true);
    expect(await deliveryStatus(a.branch1, d.id, 'accepted', t0)).toBe(true);
    let row = (await ownerPool.query('SELECT flow_status, flow_status_at, status FROM sale_delivery WHERE id = $1', [d.id])).rows[0];
    expect(row).toMatchObject({ flow_status: 'out_for_delivery', flow_status_at: t1, status: 'sent' });
    const t2 = new Date();
    expect(await deliveryStatus(a.branch1, d.id, 'delivered', t2)).toBe(true);
    row = (await ownerPool.query('SELECT flow_status, flow_status_at FROM sale_delivery WHERE id = $1', [d.id])).rows[0];
    expect(row).toEqual({ flow_status: 'delivered', flow_status_at: t2 });
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS d', [d.saleId])).rows[0].d);
    expect(detail.flow_status).toBe('delivered');
    expect(new Date(detail.flow_status_at).getTime()).toBe(t2.getTime());
  });

  it('entrega de outra filial, não enviada ou inexistente não muda; situação fora do formato é recusada', async () => {
    const d = await sentDelivery();
    expect(await deliveryStatus(a.branch2, d.id, 'delivered', new Date())).toBe(false);
    expect(await deliveryStatus(a.branch1, uuidV7(), 'delivered', new Date())).toBe(false);
    await ownerPool.query("UPDATE sale_delivery SET status = 'pending', external_id = NULL, sent_at = NULL WHERE id = $1", [d.id]);
    expect(await deliveryStatus(a.branch1, d.id, 'delivered', new Date())).toBe(false);
    expect((await ownerPool.query('SELECT flow_status FROM sale_delivery WHERE id = $1', [d.id])).rows[0].flow_status).toBeNull();
    await expect(deliveryStatus(a.branch1, d.id, 'lost', new Date())).rejects.toSatisfy(hasCode('FA673'));
    await expect(deliveryStatus(a.branch1, d.id, 'delivered', null)).rejects.toSatisfy(hasCode('FA673'));
    await expect(deliveryStatus(a.branch1, d.id, 'delivered', new Date(Date.now() + 2 * 86_400_000))).rejects.toSatisfy(hasCode('FA673'));
  });
});
