import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Separação dos pedidos de canais (P2): pegar, devolver e tomar o pedido; concluir sem mudança
// (pronto) ou com mudança (vai ao cliente); resposta do cliente; pedido já pago só diminui; a
// liberação sem conferir; cancelar; a fila de avisos; e a trava do caixa por filial.
let a;
let b;
let p1;
let p2;
let p3;
let noPrice;
let foreign;
let operator;

const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const iso = (offset = 0) => new Date(Date.now() + offset * 1000).toISOString();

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
const asWorker = (fn) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"), fn);
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);
const asTerminal = (fn, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), fn);
const call = (sql, params, terminal) => asTerminal(async (c) => (await c.query(sql, params)).rows[0]?.r, terminal);

const createOrder = async (items, extra = {}) => asWorker(async (c) => (await c.query('SELECT app.flow_create_quote($1, $2::jsonb) AS r', [
  a.branch1.id, JSON.stringify({ id: `FLW-${tag()}`, fulfillment: 'pickup', prepaid: false, customer: { name: 'Cliente do Flow' }, items, ...extra }),
])).rows[0].r);
const list = (user = a.admin, statuses = null, terminal) => call('SELECT app.pdv_separation_list($1, $2) AS r', [user.id, statuses], terminal);
const detail = (id, user = a.admin) => call('SELECT app.pdv_separation_detail($1, $2) AS r', [user.id, id]);
const claim = (id, user = a.admin, takeOver = false, terminal) => call('SELECT app.pdv_separation_claim($1, $2, $3) AS r', [user.id, id, takeOver], terminal);
const unclaim = (id, user = a.admin) => call('SELECT app.pdv_separation_unclaim($1, $2) AS r', [user.id, id]);
const conclude = (id, payload, user = a.admin) => call('SELECT app.pdv_separation_conclude($1, $2, $3::jsonb) AS r', [user.id, id, JSON.stringify(payload)]);
const cancel = (id, reason, user = a.admin) => call('SELECT app.pdv_separation_cancel($1, $2, $3) AS r', [user.id, id, reason]);
const answer = (externalId, changeId, accepted) => asWorker(async (c) => (await c.query(
  'SELECT app.channel_answer_change($1, $2, $3, $4) AS r', [a.branch1.id, externalId, changeId, accepted],
)).rows[0].r);
const pull = (code) => asTerminal(async (c) => (await c.query('SELECT app.pdv_quote($1) AS q', [code])).rows[0].q);
const openList = () => asTerminal(async (c) => (await c.query('SELECT app.pdv_open_quotes() AS q')).rows[0].q);
const separation = async (quoteId) => (await ownerPool.query('SELECT * FROM quote_separation WHERE quote_id = $1', [quoteId])).rows[0];
const notices = async (quoteId) => (await ownerPool.query('SELECT kind, payload FROM channel_order_notice WHERE quote_id = $1 ORDER BY created_at, id', [quoteId])).rows;
const events = async (quoteId) => (await ownerPool.query(
  `SELECT e.kind, e.product_id, e.quantity::float AS quantity, e.user_id FROM quote_separation_event e
     JOIN quote_separation s ON s.id = e.separation_id WHERE s.quote_id = $1 ORDER BY e.occurred_at, e.id`, [quoteId],
)).rows;
const externalOf = async (quoteId) => (await ownerPool.query('SELECT external_id FROM quote WHERE id = $1', [quoteId])).rows[0].external_id;
const done = (items) => ({ items, complete: true, events: [] });
const setGate = (enabled, user = a.admin) => asUser(user, (c) => c.query('SELECT app.set_channel_separation($1, $2)', [a.branch1.id, enabled]));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const newProduct = async (admin, price) => {
    const barcode = gtin();
    const id = await asUser(admin, async (c) => {
      const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode })]);
      if (price !== null) await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, price]);
      return rows[0].id;
    });
    return { id, barcode };
  };
  p1 = await newProduct(a.admin, 10);
  p2 = await newProduct(a.admin, 4);
  p3 = await newProduct(a.admin, 7.5);
  noPrice = await newProduct(a.admin, null);
  foreign = await newProduct(b.admin, 3);
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
});
afterAll(async () => {
  await ownerPool.query('UPDATE branch SET channel_separation = false WHERE id = $1', [a.branch1.id]);
  await closePools();
});

describe('permissão', () => {
  it('existe e só o Administrador tem; sem ela, nada da separação', async () => {
    expect((await ownerPool.query("SELECT module, name FROM permission WHERE code = 'pdv.separation'")).rows)
      .toEqual([{ module: 'Vendas', name: 'Separar pedidos de canais no PDV' }]);
    expect((await ownerPool.query(
      "SELECT count(*)::int AS n FROM role_permission rp JOIN permission p ON p.id = rp.permission_id WHERE p.code = 'pdv.separation'",
    )).rows[0].n).toBe(0);
    const order = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    await expect(list(operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(detail(order.id, operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(claim(order.id, operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(unclaim(order.id, operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(conclude(order.id, done([{ product_id: p1.id, quantity: '1' }]), operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(cancel(order.id, 'Sem estoque', operator)).rejects.toSatisfy(hasCode('FA002'));
    // A chave da filial: quem configura o Flow.
    await expect(setGate(true, operator)).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('pegar, devolver e tomar', () => {
  it('a separar na lista; pegar avisa a plataforma uma vez; outra pessoa só tomando', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '2' }]);
    const listed = (await list()).find((r) => r.id === order.id);
    expect(listed).toMatchObject({ code: order.code, source: 'flow', status: 'pending', item_count: 1, holder_name: null });
    expect((await list(a.admin, ['separating'])).map((r) => r.id)).not.toContain(order.id);
    await expect(list(a.admin, ['other'])).rejects.toSatisfy(hasCode('FA699'));
    // Filial de outro terminal não vê nem pega.
    expect((await list(a.admin, null, a.terminal2)).map((r) => r.id)).not.toContain(order.id);
    await expect(claim(order.id, a.admin, false, a.terminal2)).rejects.toSatisfy(hasCode('FA006'));

    expect(await claim(order.id)).toEqual({ status: 'separating', taken_over: false });
    expect(await claim(order.id)).toEqual({ status: 'separating', taken_over: false });
    expect((await list(a.admin, ['separating'])).find((r) => r.id === order.id)).toMatchObject({ status: 'separating', holder_name: a.admin.name });
    await expect(claim(order.id, a.secondAdmin)).rejects.toSatisfy(hasCode('FA716'));
    await expect(unclaim(order.id, a.secondAdmin)).rejects.toSatisfy(hasCode('FA715'));
    await expect(conclude(order.id, done([{ product_id: p1.id, quantity: '2' }]), a.secondAdmin)).rejects.toSatisfy(hasCode('FA715'));
    await expect(cancel(order.id, 'Cliente desistiu', a.secondAdmin)).rejects.toSatisfy(hasCode('FA716'));
    expect(await claim(order.id, a.secondAdmin, true)).toEqual({ status: 'separating', taken_over: true });
    expect((await separation(order.id)).holder_id).toBe(a.secondAdmin.id);
    await unclaim(order.id, a.secondAdmin);
    expect(await separation(order.id)).toMatchObject({ status: 'pending', holder_id: null, holder_terminal_id: null, claimed_at: null });
    expect(await claim(order.id)).toEqual({ status: 'separating', taken_over: false });
    expect((await events(order.id)).map((e) => [e.kind, e.user_id])).toEqual([
      ['claimed', a.admin.id], ['taken_over', a.secondAdmin.id], ['unclaimed', a.secondAdmin.id], ['claimed', a.admin.id],
    ]);
    expect((await notices(order.id)).map((n) => n.kind)).toEqual(['separating']);
    expect((await notices(order.id))[0].payload).toEqual({ source: 'flow', order_id: await externalOf(order.id), quote_code: order.code });
  });
});

describe('concluir', () => {
  it('sem mudança: pronto, aviso de pronto, e o caixa leva os itens da proposta', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '2', unit_price: '9.00' }, { barcode: p2.barcode, quantity: '1' }]);
    await claim(order.id);
    // Ordem e linhas diferentes não contam como mudança.
    const result = await conclude(order.id, { items: [{ product_id: p2.id, quantity: '1' }, { product_id: p1.id, quantity: '2.000' }], complete: true });
    expect(result.status).toBe('ready');
    expect(await separation(order.id)).toMatchObject({ status: 'ready', proposal_id: result.proposal_id, holder_id: null });
    expect((await notices(order.id)).map((n) => n.kind)).toEqual(['separating', 'ready']);
    const pulled = await pull(order.code);
    expect(pulled.items).toEqual([
      { line: 1, product_id: p2.id, quantity: 1, unit_price: 4, discount: 0, total: 4, release: null, zero_stock_release: null },
      { line: 2, product_id: p1.id, quantity: 2, unit_price: 10, discount: 2, total: 18, release: null, zero_stock_release: null },
    ]);
    expect(pulled.total).toBe(22);
    // Pronto não volta para a separação.
    await expect(claim(order.id)).rejects.toSatisfy(hasCode('FA715'));
    const shown = await detail(order.id);
    expect(shown).toMatchObject({ status: 'ready', proposal_id: result.proposal_id });
    expect(shown.proposal.map((i) => [i.product_id, i.quantity])).toEqual([[p2.id, 1], [p1.id, 2]]);
    expect(shown.items.map((i) => [i.product_id, i.quantity])).toEqual([[p1.id, 2], [p2.id, 1]]);
    expect(shown.events.map((e) => e.kind)).toEqual(['claimed', 'ready']);
  });

  it('com mudança: vai ao cliente; recusou volta à separação; aceitou fica pronto', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '4', unit_price: '9.00' }, { barcode: p2.barcode, quantity: '1' }]);
    const external = await externalOf(order.id);
    await claim(order.id);
    // 4 viram 3 (o desconto acompanha por unidade), sai o p2, entra o p3 com o preço da loja.
    const first = await conclude(order.id, { items: [{ product_id: p1.id, quantity: '3' }, { product_id: p3.id, quantity: '2' }], complete: true });
    expect(first.status).toBe('awaiting_customer');
    const change = (await notices(order.id)).find((n) => n.kind === 'change').payload;
    expect(change).toMatchObject({
      source: 'flow', order_id: external, quote_code: order.code, change_id: first.proposal_id, total_before: 40, total_after: 42,
    });
    expect(change.original.map((i) => [i.barcode, i.quantity, i.total])).toEqual([[p1.barcode, 4, 36], [p2.barcode, 1, 4]]);
    expect(change.proposed.map((i) => [i.barcode, i.quantity, i.unit_price, i.discount, i.total])).toEqual([
      [p1.barcode, 3, 10, 3, 27], [p3.barcode, 2, 7.5, 0, 15],
    ]);
    // Aguardando o cliente: não vai ao caixa com a trava ligada, nem volta para a separação.
    await setGate(true);
    await expect(pull(order.code)).rejects.toSatisfy(hasCode('FA719'));
    expect((await openList()).map((q) => q.id)).not.toContain(order.id);
    await expect(claim(order.id)).rejects.toSatisfy(hasCode('FA715'));
    // Resposta para outra alteração, pedido de outro número ou sem resposta: nada acontece.
    expect(await answer(external, '019a0000-0000-7000-8000-000000000001', true)).toBe('ignored');
    expect(await answer('outro', first.proposal_id, true)).toBe('ignored');
    expect(await answer(external, first.proposal_id, null)).toBe('ignored');
    expect(await answer(external, first.proposal_id, false)).toBe('rejected');
    expect(await separation(order.id)).toMatchObject({ status: 'rejected', proposal_id: null, concluded_at: null });
    expect(await answer(external, first.proposal_id, true)).toBe('ignored');
    await expect(pull(order.code)).rejects.toSatisfy(hasCode('FA719'));
    // Recusado: pega de novo e manda outra proposta; o cliente aceita.
    expect(await claim(order.id)).toEqual({ status: 'separating', taken_over: false });
    const second = await conclude(order.id, { items: [{ product_id: p1.id, quantity: '3' }], complete: true });
    expect(second.status).toBe('awaiting_customer');
    expect(await answer(external, second.proposal_id, true)).toBe('accepted');
    expect((await separation(order.id)).status).toBe('ready');
    expect((await pull(order.code)).items).toEqual([
      { line: 1, product_id: p1.id, quantity: 3, unit_price: 10, discount: 3, total: 27, release: null, zero_stock_release: null },
    ]);
    const open = (await openList()).find((q) => q.id === order.id);
    expect([open.total, open.item_count]).toEqual([27, 1]);
    expect((await notices(order.id)).map((n) => n.kind)).toEqual(['separating', 'change', 'change', 'ready']);
    expect((await events(order.id)).map((e) => e.kind)).toEqual(['claimed', 'sent_to_customer', 'rejected', 'claimed', 'sent_to_customer', 'accepted']);
    // Só a rotina do Flow responde.
    await expect(asUser(a.admin, (c) => c.query('SELECT app.channel_answer_change($1, $2, $3, true)', [a.branch1.id, external, second.proposal_id])))
      .rejects.toSatisfy(hasCode('FA002'));
    await setGate(false);
  });

  it('pedido já pago: só diminui ou tira item', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '2' }, { barcode: p2.barcode, quantity: '1' }], { prepaid: true });
    await claim(order.id);
    await expect(conclude(order.id, done([{ product_id: p1.id, quantity: '3' }, { product_id: p2.id, quantity: '1' }]))).rejects.toSatisfy(hasCode('FA717'));
    await expect(conclude(order.id, done([{ product_id: p1.id, quantity: '2' }, { product_id: p3.id, quantity: '1' }]))).rejects.toSatisfy(hasCode('FA717'));
    expect((await separation(order.id)).status).toBe('separating');
    expect((await conclude(order.id, done([{ product_id: p1.id, quantity: '1.5' }]))).status).toBe('awaiting_customer');
  });

  it('sem conferir tudo: quem libera precisa da permissão; a conferência do PDV vai para o histórico', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '24' }]);
    await claim(order.id);
    const items = [{ product_id: p1.id, quantity: '24' }];
    await expect(conclude(order.id, { items, complete: false })).rejects.toSatisfy(hasCode('FA711'));
    await expect(conclude(order.id, { items, complete: false, release_user_id: operator.id })).rejects.toSatisfy(hasCode('FA711'));
    await expect(conclude(order.id, { items, complete: false, release_user_id: b.admin.id })).rejects.toSatisfy(hasCode('FA711'));
    const result = await conclude(order.id, {
      items, complete: false, release_user_id: a.secondAdmin.id,
      events: [
        { kind: 'quantity', product_id: p1.id, quantity: '20', at: iso(-3) },
        { kind: 'reset', at: iso(-2) },
        { kind: 'added', product_id: p2.id, quantity: '1', at: iso(-1) },
      ],
    });
    expect(result.status).toBe('ready');
    // Os registros do PDV ficam com a hora em que aconteceram (aqui, antes de pegar).
    expect((await events(order.id)).map((e) => [e.kind, e.product_id, e.quantity, e.user_id])).toEqual([
      ['quantity', p1.id, 20, a.admin.id],
      ['reset', null, null, a.admin.id],
      ['added', p2.id, 1, a.admin.id],
      ['claimed', null, null, a.admin.id],
      ['release', null, null, a.secondAdmin.id],
      ['ready', null, null, a.admin.id],
    ]);
  });

  it('fora do formato, sem itens ou produto que a loja não vende: recusa sem mudar nada', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    await claim(order.id);
    const item = { product_id: p1.id, quantity: '1' };
    const bad = [
      'x',
      { items: 'x', complete: true },
      { items: [item] },
      { items: [item], complete: 'sim' },
      { items: [item], complete: true, events: 'x' },
      { items: [item], complete: true, release_user_id: 'x' },
      { items: Array.from({ length: 1000 }, () => item), complete: true },
      { items: [item], complete: true, events: Array.from({ length: 501 }, () => ({ kind: 'reset', at: iso() })) },
      { items: ['x'], complete: true },
      { items: [{ product_id: 'x', quantity: '1' }], complete: true },
      { items: [{ product_id: p1.id }], complete: true },
      { items: [{ product_id: p1.id, quantity: '1.2345' }], complete: true },
      { items: [{ product_id: p1.id, quantity: '0' }], complete: true },
      { items: [{ product_id: p1.id, quantity: '100001' }], complete: true },
      { items: [item, { product_id: p1.id, quantity: '2' }], complete: true },
      { items: [item], complete: true, events: ['x'] },
      { items: [item], complete: true, events: [{ kind: 'release', at: iso() }] },
      { items: [item], complete: true, events: [{ kind: 'reset' }] },
      { items: [item], complete: true, events: [{ kind: 'reset', at: '2026-12-01 10:00' }] },
      { items: [item], complete: true, events: [{ kind: 'reset', at: iso(), quantity: '1' }] },
      { items: [item], complete: true, events: [{ kind: 'reset', at: iso(), product_id: p1.id }] },
      { items: [item], complete: true, events: [{ kind: 'quantity', at: iso(), quantity: '1' }] },
      { items: [item], complete: true, events: [{ kind: 'added', at: iso(), product_id: p1.id }] },
      { items: [item], complete: true, events: [{ kind: 'added', at: iso(), product_id: p1.id, quantity: '0' }] },
      { items: [item], complete: true, events: [{ kind: 'added', at: iso(), product_id: foreign.id, quantity: '1' }] },
    ];
    for (const payload of bad) {
      await expect(conclude(order.id, payload), JSON.stringify(payload).slice(0, 80)).rejects.toSatisfy(hasCode('FA699'));
    }
    await expect(conclude(order.id, done([]))).rejects.toSatisfy(hasCode('FA718'));
    await expect(conclude(order.id, done([{ product_id: foreign.id, quantity: '1' }]))).rejects.toSatisfy(hasCode('FA700'));
    await expect(conclude(order.id, done([{ product_id: noPrice.id, quantity: '1' }]))).rejects.toSatisfy(hasCode('FA700'));
    expect(await separation(order.id)).toMatchObject({ status: 'separating', proposal_id: null });
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM quote_separation_item i JOIN quote_separation s ON s.id = i.separation_id WHERE s.quote_id = $1', [order.id])).rows[0].n).toBe(0);
    // No limite: 999 itens não cabem em produtos diferentes aqui, mas 500 registros e 100.000 unidades passam.
    const result = await conclude(order.id, {
      items: [{ product_id: p1.id, quantity: '100000' }], complete: true,
      events: Array.from({ length: 500 }, () => ({ kind: 'reset', at: iso() })),
    });
    expect(result.status).toBe('awaiting_customer');
  });
});

describe('cancelar e a trava do caixa', () => {
  it('a loja cancela com motivo; o pedido sai da separação e do caixa; a plataforma é avisada', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    await expect(cancel(order.id, 'x')).rejects.toSatisfy(hasCode('FA699'));
    await expect(cancel(order.id, null)).rejects.toSatisfy(hasCode('FA699'));
    await cancel(order.id, '  Produto em falta  ');
    expect((await ownerPool.query('SELECT status FROM quote WHERE id = $1', [order.id])).rows[0].status).toBe('cancelled');
    expect((await notices(order.id))).toEqual([
      { kind: 'cancelled', payload: { source: 'flow', order_id: await externalOf(order.id), quote_code: order.code, reason: 'Produto em falta' } },
    ]);
    expect((await events(order.id)).map((e) => e.kind)).toEqual(['cancelled']);
    await expect(claim(order.id)).rejects.toSatisfy(hasCode('FA715'));
    await expect(pull(order.code)).rejects.toSatisfy(hasCode('FA885'));
    expect((await list()).map((r) => r.id)).not.toContain(order.id);
    // Cancelado durante a separação (por quem está com ele): o pedido fica livre.
    const other = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    await claim(other.id);
    await cancel(other.id, 'Cliente desistiu');
    expect(await separation(other.id)).toMatchObject({ status: 'pending', holder_id: null });
  });

  it('trava desligada: o pedido vai ao caixa como chegou; ligada: só pronto', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    expect((await pull(order.code)).items.map((i) => i.product_id)).toEqual([p1.id]);
    await setGate(true);
    expect((await ownerPool.query('SELECT channel_separation FROM v_branch WHERE id = $1', [a.branch1.id])).rows[0].channel_separation).toBe(true);
    await expect(pull(order.code)).rejects.toSatisfy(hasCode('FA719'));
    expect((await openList()).map((q) => q.id)).not.toContain(order.id);
    // O orçamento do PDV não passa pela separação.
    expect((await openList()).every((q) => q.source === 'pdv' || q.id !== order.id)).toBe(true);
    await claim(order.id);
    await conclude(order.id, done([{ product_id: p1.id, quantity: '1' }]));
    expect((await pull(order.code)).code).toBe(order.code);
    expect((await openList()).map((q) => q.id)).toContain(order.id);
    await setGate(null);
    expect((await ownerPool.query('SELECT channel_separation FROM branch WHERE id = $1', [a.branch1.id])).rows[0].channel_separation).toBe(false);
  });
});

describe('registro', () => {
  it('itens e histórico não mudam; outro grupo não vê', async () => {
    const order = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    await claim(order.id);
    await conclude(order.id, done([{ product_id: p1.id, quantity: '1' }]));
    const s = await separation(order.id);
    await expect(ownerPool.query('UPDATE quote_separation_item SET quantity = 2 WHERE separation_id = $1', [s.id])).rejects.toSatisfy(hasCode('FA107'));
    await expect(ownerPool.query("UPDATE quote_separation_event SET note = 'x' WHERE separation_id = $1", [s.id])).rejects.toSatisfy(hasCode('FA107'));
    for (const view of ['v_quote_separation', 'v_channel_order_notice']) {
      expect(await asUser(b.admin, async (c) => (await c.query(`SELECT count(*)::int AS n FROM ${view} WHERE quote_id = $1`, [order.id])).rows[0].n)).toBe(0);
      expect(await asUser(a.admin, async (c) => (await c.query(`SELECT count(*)::int AS n FROM ${view} WHERE quote_id = $1`, [order.id])).rows[0].n)).toBeGreaterThan(0);
    }
    for (const view of ['v_quote_separation_item', 'v_quote_separation_event']) {
      expect(await asUser(b.admin, async (c) => (await c.query(`SELECT count(*)::int AS n FROM ${view} WHERE separation_id = $1`, [s.id])).rows[0].n)).toBe(0);
      expect(await asUser(a.admin, async (c) => (await c.query(`SELECT count(*)::int AS n FROM ${view} WHERE separation_id = $1`, [s.id])).rows[0].n)).toBeGreaterThan(0);
    }
  });
});

describe('retaguarda', () => {
  it('a trava e os avisos por filial, só nas filiais de quem configura o Flow', async () => {
    const settings = (user) => asUser(user, async (c) => (await c.query('SELECT * FROM app.channel_separation_settings()')).rows);
    await setGate(true);
    const order = await createOrder([{ barcode: p1.barcode, quantity: '1' }]);
    await claim(order.id);
    await ownerPool.query("INSERT INTO channel_order_notice (economic_group_id, branch_id, quote_id, kind, payload, status, last_error) VALUES ($1, $2, $3, 'ready', '{}', 'failed', 'HTTP 422')",
      [a.group.id, a.branch1.id, order.id]);
    const mine = await settings(a.admin);
    const row = mine.find((r) => r.branch_id === a.branch1.id);
    expect(row.enabled).toBe(true);
    expect(row.notices_waiting).toBeGreaterThanOrEqual(1);
    expect(row.notices_failed).toBeGreaterThanOrEqual(1);
    expect(mine.find((r) => r.branch_id === a.branch2.id)).toMatchObject({ enabled: false });
    expect((await settings(b.admin)).map((r) => r.branch_id)).not.toContain(a.branch1.id);
    expect(await settings(operator)).toEqual([]);
    await setGate(false);
  });
});
