import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Etapa 9 (9F-2): a venda do balcão com entrega sobe com o endereço e fica na fila para o Flow;
// venda de pedido do Flow não leva entrega; venda cancelada cancela a entrega que não saiu.
let a;
let b;
let product;
let operator;
let session;
let session2;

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
let sequence = 0;
const push = (entries, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
const codes = (results) => results.map((r) => [r.status, r.code]);
let saleNumber = 700000 + randomInt(90000);
const sale = (overrides = {}) => {
  saleNumber += 1;
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: iso(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 10 }], subtotal: 10, discount_total: 0, total: 10, ...overrides,
  };
};
const delivery = (saleId, overrides = {}) => ({
  sale_id: saleId, address: ' Rua das Flores, 10 - Centro ', contact_name: ' Joana ', phone: '(41) 99999-0000', note: ' Portão azul ', ...overrides,
});
const deliveryOf = async (saleId) => (await ownerPool.query('SELECT * FROM sale_delivery WHERE sale_id = $1', [saleId])).rows;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  product = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id };
  });
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  for (const branch of [a.branch1, a.branch2]) {
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, branch.id]);
  }
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  session2 = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
  await push([['cash_session_open', { id: session2, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]], a.terminal2);
});
afterAll(closePools);

describe('venda do balcão com entrega', () => {
  it('sobe depois da venda e fica na fila para o Flow, com o endereço limpo', async () => {
    const sold = sale();
    expect(codes(await push([['sale', sold], ['sale_delivery', delivery(sold.id)]]))).toEqual([['applied', null], ['applied', null]]);
    const [saved] = await deliveryOf(sold.id);
    expect(saved).toMatchObject({
      economic_group_id: a.group.id, branch_id: a.branch1.id, address: 'Rua das Flores, 10 - Centro', contact_name: 'Joana',
      phone: '41999990000', note: 'Portão azul', status: 'pending', external_id: null, attempts: 0, sent_at: null,
    });
    // Mandada de novo (outro registro do mesmo envio): fica a primeira.
    expect(codes(await push([['sale_delivery', delivery(sold.id, { address: 'Outra rua, 99' })]]))).toEqual([['applied', null]]);
    expect((await deliveryOf(sold.id)).map((d) => d.address)).toEqual(['Rua das Flores, 10 - Centro']);
    // Sem telefone, contato e observação: só o endereço.
    const plain = sale();
    await push([['sale', plain], ['sale_delivery', { sale_id: plain.id, address: 'Av. Brasil, 500', phone: null }]]);
    expect((await deliveryOf(plain.id))[0]).toMatchObject({ address: 'Av. Brasil, 500', phone: null, contact_name: null, note: null });
  });

  it('entrega fora do formato, de venda de outro terminal ou inexistente vira conflito', async () => {
    const sold = sale();
    await push([['sale', sold]]);
    const bad = [
      delivery('x'), delivery(sold.id, { address: 12 }), delivery(sold.id, { address: 1234567 }), delivery(sold.id, { address: '   ' }), delivery(sold.id, { address: 'Rua' }),
      delivery(sold.id, { address: 'x'.repeat(501) }), delivery(sold.id, { phone: '123' }), delivery(sold.id, { phone: 41999990000 }),
      delivery(sold.id, { note: 'x'.repeat(501) }), delivery(sold.id, { contact_name: 'x'.repeat(121) }), { address: 'Rua das Flores, 10' },
    ];
    for (const payload of bad) {
      expect(codes(await push([['sale_delivery', payload]]))).toEqual([['conflict', 'FA665']]);
    }
    // Venda de outro terminal, inexistente ou de outro grupo.
    expect(codes(await push([['sale_delivery', delivery(sold.id)]], a.terminal2))).toEqual([['conflict', 'FA665']]);
    expect(codes(await push([['sale_delivery', delivery(uuidV7())]]))).toEqual([['conflict', 'FA665']]);
    expect(codes(await push([['sale_delivery', delivery(sold.id)]], b.terminal1))).toEqual([['conflict', 'FA665']]);
    expect(await deliveryOf(sold.id)).toEqual([]);
  });

  it('venda de pedido do Flow leva a entrega só no FarmaERP (não vai ao Flow); cancelada, a entrega cancela', async () => {
    const order = await run(
      (c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"),
      async (c) => (await c.query('SELECT app.flow_create_quote($1, $2::jsonb) AS r', [a.branch1.id, JSON.stringify({
        id: `FLW-${tag()}`, fulfillment: 'delivery', delivery_address: 'Rua A, 1',
        items: [{ product_code: String((await ownerPool.query('SELECT code FROM product WHERE id = $1', [product.id])).rows[0].code), quantity: '1' }],
      })])).rows[0].r,
    );
    const sold = sale({ quote_id: order.id, items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10, quote_id: order.id }] });
    expect(codes(await push([['sale', sold], ['sale_delivery', delivery(sold.id)]]))).toEqual([['applied', null], ['applied', null]]);
    expect((await deliveryOf(sold.id)).map((d) => d.status)).toEqual(['channel']);
    // No controle de entregas do caixa: entre as entregas, e não no bloco de pedidos do Flow.
    const list = await run((c) => setTerminal(c, a.terminal1.id), async (c) => (await c.query('SELECT app.pdv_deliveries() AS r')).rows[0].r);
    expect(list.deliveries.find((d) => d.sale_id === sold.id)).toMatchObject({ status: 'channel', address: 'Rua das Flores, 10 - Centro' });
    expect(list.flow_orders.map((o) => o.sale_id)).not.toContain(sold.id);
    // Fora da fila do Flow.
    const queued = await run(
      (c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"),
      async (c) => (await c.query('SELECT * FROM app.flow_delivery_claim(100)')).rows,
    );
    const deliveryId = (await deliveryOf(sold.id))[0].id;
    expect(queued.map((r) => r.out_id)).not.toContain(deliveryId);
    // O Flow é avisado pela fila do pedido: vendido, com o id da entrega.
    const notices = async (quoteId) => (await ownerPool.query('SELECT kind, payload FROM channel_order_notice WHERE quote_id = $1 ORDER BY created_at, id', [quoteId])).rows;
    const saleCode = (await ownerPool.query('SELECT code FROM sale WHERE id = $1', [sold.id])).rows[0].code;
    expect(await notices(order.id)).toEqual([{ kind: 'invoiced', payload: {
      source: 'flow', order_id: expect.any(String), quote_code: order.code, sale_code: saleCode, total: 10, delivery_id: deliveryId,
    } }]);
    // Com esse id, a situação contada pelo Flow chega à entrega.
    const flowStatus = (status, id = deliveryId) => run(
      (c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"),
      async (c) => (await c.query('SELECT app.flow_delivery_status($1, $2, $3, now(), NULL) AS r', [a.branch1.id, id, status])).rows[0].r,
    );
    expect(await flowStatus('delivered')).toBe(true);
    expect((await deliveryOf(sold.id))[0].flow_status).toBe('delivered');
    await ownerPool.query("UPDATE sale SET canceled_at = now(), cancel_reason = 'Teste de cancelamento', deleted_at = now() WHERE id = $1", [sold.id]);
    expect((await deliveryOf(sold.id)).map((d) => d.status)).toEqual(['cancelled']);
    expect((await notices(order.id)).map((n) => n.kind)).toEqual(['invoiced', 'cancelled']);
    expect((await notices(order.id))[1].payload).toMatchObject({ reason: 'Venda cancelada na loja', sale_code: saleCode });
    // Entrega cancelada não recebe mais a situação.
    expect(await flowStatus('failed')).toBe(false);
    // Retirada: o aviso sai com a venda, sem entrega.
    const pickup = await run(
      (c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"),
      async (c) => (await c.query('SELECT app.flow_create_quote($1, $2::jsonb) AS r', [a.branch1.id, JSON.stringify({
        id: `FLW-${tag()}`, fulfillment: 'pickup',
        items: [{ product_code: String((await ownerPool.query('SELECT code FROM product WHERE id = $1', [product.id])).rows[0].code), quantity: '1' }],
      })])).rows[0].r,
    );
    const taken = sale({ quote_id: pickup.id });
    expect(codes(await push([['sale', taken]]))).toEqual([['applied', null]]);
    expect((await notices(pickup.id)).map((n) => [n.kind, n.payload.delivery_id])).toEqual([['invoiced', null]]);
    // Orçamento do PDV não impede a entrega.
    const pdvQuote = { id: uuidV7(), number: randomInt(1, 1e8), seller_id: operator.id, customer_id: null, card_number: null, quoted_at: iso(),
      items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }], subtotal: 10, discount_total: 0, total: 10 };
    expect(codes(await push([['quote', pdvQuote]]))).toEqual([['applied', null]]);
    const fromQuote = sale({ quote_id: pdvQuote.id });
    expect(codes(await push([['sale', fromQuote], ['sale_delivery', delivery(fromQuote.id)]])).map(([s]) => s)).toEqual(['applied', 'applied']);
    // Orçamento do PDV não gera aviso a canal, nem quando a venda é cancelada.
    await ownerPool.query("UPDATE sale SET canceled_at = now(), cancel_reason = 'Teste de cancelamento' WHERE id = $1", [fromQuote.id]);
    expect(await notices(pdvQuote.id)).toEqual([]);
  });

  it('venda cancelada cancela a entrega que não saiu; a enviada vai cancelar no Flow', async () => {
    const pending = sale();
    const sent = sale();
    await push([['sale', pending], ['sale_delivery', delivery(pending.id)], ['sale', sent], ['sale_delivery', delivery(sent.id)]]);
    await ownerPool.query("UPDATE sale_delivery SET status = 'sent', sent_at = now(), external_id = 'ENT-1' WHERE sale_id = $1", [sent.id]);
    const cancel = (id) => ownerPool.query(
      "UPDATE sale SET canceled_at = now(), cancel_reason = 'Cliente desistiu da compra' WHERE id = $1", [id],
    );
    await cancel(pending.id);
    await cancel(sent.id);
    expect((await deliveryOf(pending.id))[0].status).toBe('cancelled');
    // A já enviada passa a cancelar no Flow (9F-3a).
    expect((await deliveryOf(sent.id))[0].status).toBe('cancel_pending');
    // Mudança que não é o cancelamento não mexe na entrega.
    const other = sale();
    await push([['sale', other], ['sale_delivery', delivery(other.id)]]);
    await ownerPool.query('UPDATE sale SET updated_at = now() WHERE id = $1', [other.id]);
    await ownerPool.query('UPDATE sale SET canceled_at = NULL WHERE id = $1', [other.id]);
    expect((await deliveryOf(other.id))[0].status).toBe('pending');
    // Entrega que chega depois do cancelamento já entra cancelada.
    const late = sale();
    await push([['sale', late]]);
    await cancel(late.id);
    await push([['sale_delivery', delivery(late.id)]]);
    expect((await deliveryOf(late.id))[0].status).toBe('cancelled');
  });

  it('retaguarda: quem vê as vendas da filial vê a entrega; endereço e contato não mudam', async () => {
    const sold = sale();
    await push([['sale', sold], ['sale_delivery', delivery(sold.id)]]);
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS d', [sold.id])).rows[0].d);
    expect(detail).toMatchObject({ address: 'Rua das Flores, 10 - Centro', phone: '41999990000', status: 'pending', contact_name: 'Joana', note: 'Portão azul' });
    expect(await asUser(b.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS d', [sold.id])).rows[0].d)).toBeNull();
    expect(await asUser(operator, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS d', [sold.id])).rows[0].d)).toBeNull();
    expect(await asUser(b.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_delivery WHERE sale_id = $1', [sold.id])).rows[0].n)).toBe(0);
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_delivery WHERE sale_id = $1', [sold.id])).rows[0].n)).toBe(1);
    expect(await asUser(operator, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_delivery WHERE sale_id = $1', [sold.id])).rows[0].n)).toBe(0);
    // O endereço muda só pela correção pedida pelo Flow (com histórico); o contato não muda.
    await expect(ownerPool.query("UPDATE sale_delivery SET contact_name = 'Outra pessoa' WHERE sale_id = $1", [sold.id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(asUser(a.admin, (c) => c.query("SELECT app.sync_apply_sale_delivery(t, $1, '{}'::jsonb) FROM terminal t LIMIT 1", [a.group.id])))
      .rejects.toMatchObject({ code: '42501' });
    await expect(ownerPool.query("UPDATE sale_delivery SET status = 'sent' WHERE sale_id = $1", [sold.id])).rejects.toSatisfy(hasCode('FA665'));
  });
});
