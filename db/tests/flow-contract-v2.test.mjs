import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// D4 (contrato do Flow v2): a entrega vai com a forma, a taxa e o pagamento completo; os avisos
// "accepted" (nota autorizada) e "finished" (baixada no caixa) com novas tentativas; e o romaneio e
// o entregador que o Flow conta no aviso delivery.status.
let a;
let product;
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
const iso = () => new Date().toISOString();
const XML = `<nfeProc versao="4.00">${'x'.repeat(200)}</nfeProc>`;
const accessKey = () => Array.from({ length: 44 }, () => randomInt(10)).join('');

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
const asTerminal = (terminal, fn) => run((c) => setTerminal(c, terminal.id), fn);
const asWorker = (fn) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"), fn);
let sequence = 0;
const push = (terminal, entries) => asTerminal(terminal, async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
const codes = (results) => results.map((r) => [r.status, r.code]);
let session;
let saleNumber = 600000 + randomInt(90000);

/** Venda com entrega: pagamentos [[forma, valor, na entrega?]] e os dados da entrega. */
async function deliverySale(payments, delivery = {}) {
  saleNumber += 1;
  const total = payments.reduce((sum, [, amount]) => sum + amount, 0);
  const sale = {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: iso(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: total, discount: 0, total }],
    payments: payments.map(([method, amount]) => ({ id: uuidV7(), method, amount })), subtotal: total, discount_total: 0, total,
  };
  expect(codes(await push(a.terminal1, [['sale', sale], ['sale_delivery', { sale_id: sale.id, address: 'Rua das Flores, 10', ...delivery }]])))
    .toEqual([['applied', null], ['applied', null]]);
  return { saleId: sale.id, id: (await ownerPool.query('SELECT id FROM sale_delivery WHERE sale_id = $1', [sale.id])).rows[0].id };
}
/** Já no Flow (número de lá). */
const markSent = (id) => ownerPool.query("UPDATE sale_delivery SET status = 'sent', external_id = $2, sent_at = now() WHERE id = $1", [id, `FE-${tag()}`]);
/** Nota autorizada (emitida 5 minutos antes da autorização). */
const authorize = (saleId, at = new Date(Date.now() - 60_000)) => ownerPool.query(
  "INSERT INTO fiscal_document (economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, emitted_at, protocol, authorized_at) VALUES ($1, $2, $3, $4, '65', 1, $5, $6, 2, 1, 'authorized', $7, $8, '135260000000009', $9)",
  [a.group.id, a.branch1.id, a.terminal1.id, saleId, randomInt(1, 999_999_999), accessKey(), XML, new Date(at.getTime() - 300_000), at],
);
const settle = (id, receipts) => push(a.terminal1, [['delivery_settlement', {
  sale_delivery_id: id, cash_session_id: session, operator_id: operator.id, settled_at: iso(), receipts,
}]]);
const noticeClaim = async () => asWorker(async (c) => (await c.query('SELECT * FROM app.flow_notice_claim(100)')).rows);
const noticeOf = async (id) => (await noticeClaim()).filter((r) => r.out_id === id);
const result = (id, status, outcome, error = null) =>
  asWorker((c) => c.query('SELECT app.flow_notice_result($1, $2, $3, $4)', [id, status, outcome, error]));
const row = async (id) => (await ownerPool.query('SELECT * FROM sale_delivery WHERE id = $1', [id])).rows[0];
/** Tira a espera para a próxima rodada ver a entrega. */
const due = (id) => ownerPool.query('UPDATE sale_delivery SET notice_next_at = now() - interval \'1 second\' WHERE id = $1', [id]);
const status = (id, s, at, route = null) => asWorker(async (c) => (await c.query(
  'SELECT app.flow_delivery_status($1, $2, $3, $4, $5::jsonb) AS r', [a.branch1.id, id, s, at, route === null ? null : JSON.stringify(route)],
)).rows[0].r);
const minutesFromNow = (date) => (new Date(date).getTime() - Date.now()) / 60_000;

beforeAll(async () => {
  ({ a } = await createFixtures());
  product = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id };
  });
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  expect(codes(await push(a.terminal1, [['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 200 }]])))
    .toEqual([['applied', null]]);
  await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'flw_v2']));
});
afterAll(closePools);

describe('envio com o pagamento completo', () => {
  it('a receber: formas combinadas, troco para e troco do entregador; forma, taxa e referência', async () => {
    const d = await deliverySale([['cash', 20], ['credit_card', 10]], {
      payment_on_delivery: true, change_for: '50.00', mode: 'express', fee: '6.50', fee_source: 'flow', reference: 'Portão azul',
    });
    const [claimed] = (await asWorker(async (c) => (await c.query('SELECT * FROM app.flow_delivery_claim(100)')).rows)).filter((r) => r.out_id === d.id);
    expect(claimed.out_payload).toMatchObject({
      paid: false, amount_to_collect: '30.00', mode: 'express', fee: '6.50', reference: 'Portão azul',
      payment: {
        on_delivery: true, change_for: '50.00', change_out: '30.00',
        methods: [{ method: 'cash', amount: '20.00' }, { method: 'credit_card', amount: '10.00' }],
      },
    });
    expect(claimed.out_payload).not.toHaveProperty('scheduled_for');
  });

  it('pago na loja e agendada: nada a cobrar, sem troco, com a hora', async () => {
    const d = await deliverySale([['pix', 10]], { mode: 'scheduled', scheduled_for: '2026-12-01T14:00:00-03:00' });
    const [claimed] = (await asWorker(async (c) => (await c.query('SELECT * FROM app.flow_delivery_claim(100)')).rows)).filter((r) => r.out_id === d.id);
    expect(claimed.out_payload).toMatchObject({
      paid: true, amount_to_collect: '0.00', mode: 'scheduled', fee: '0.00',
      payment: { on_delivery: false, methods: [], change_out: '0.00' },
    });
    expect(new Date(claimed.out_payload.scheduled_for).toISOString()).toBe('2026-12-01T17:00:00.000Z');
    expect(claimed.out_payload.payment).not.toHaveProperty('change_for');
    expect(claimed.out_payload).not.toHaveProperty('reference');
  });
});

describe('avisos ao Flow', () => {
  it('aceita quando a nota é autorizada; finalizada quando o caixa baixa; com novas tentativas', async () => {
    const d = await deliverySale([['cash', 23]], { payment_on_delivery: true, change_for: '50.00' });
    // Nota em contingência (ainda não autorizada): nada a avisar.
    const offline = await deliverySale([['pix', 10]]);
    await markSent(offline.id);
    await ownerPool.query(
      "INSERT INTO fiscal_document (economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, emitted_at) VALUES ($1, $2, $3, $4, '65', 1, $5, $6, 2, 9, 'contingency', $7, now())",
      [a.group.id, a.branch1.id, a.terminal1.id, offline.saleId, randomInt(1, 999_999_999), accessKey(), XML],
    );
    expect(await noticeOf(offline.id)).toEqual([]);
    // Fora do Flow ainda: nada a avisar, nem com a nota.
    await authorize(d.saleId);
    expect(await noticeOf(d.id)).toEqual([]);
    await markSent(d.id);
    const authorizedAt = (await ownerPool.query('SELECT authorized_at FROM fiscal_document WHERE sale_id = $1', [d.saleId])).rows[0].authorized_at;
    const [accepted] = await noticeOf(d.id);
    expect(accepted).toMatchObject({ out_status: 'accepted', out_branch_id: a.branch1.id, out_external_id: (await row(d.id)).external_id });
    expect(accepted.out_at).toEqual(authorizedAt);
    expect(accepted.out_key).toBeInstanceOf(Buffer);
    // Reservada: a próxima rodada não pega de novo.
    expect(await noticeOf(d.id)).toEqual([]);
    expect(await row(d.id)).toMatchObject({ notice_attempts: 1 });
    await result(d.id, 'accepted', 'ok');
    expect(await row(d.id)).toMatchObject({ notice_attempts: 0, notice_next_at: null, notice_error: null, finished_sent_at: null });
    expect((await row(d.id)).accepted_sent_at).not.toBeNull();
    // Avisada: nada até a baixa.
    expect(await noticeOf(d.id)).toEqual([]);
    expect(codes(await settle(d.id, [{ method: 'cash', amount: '23.00' }]))).toEqual([['applied', null]]);
    const [finished] = await noticeOf(d.id);
    expect(finished).toMatchObject({ out_status: 'finished' });
    expect(finished.out_at).toEqual((await row(d.id)).settled_at);
    // Sem resposta: espera 1 minuto, depois 5, 15 e de hora em hora.
    await result(d.id, 'finished', 'retry', 'timeout');
    expect(await row(d.id)).toMatchObject({ notice_attempts: 1, notice_error: 'timeout', finished_sent_at: null });
    expect(minutesFromNow((await row(d.id)).notice_next_at)).toBeCloseTo(1, 0);
    expect(await noticeOf(d.id)).toEqual([]);
    for (const [attempt, minutes] of [[2, 5], [3, 15], [4, 60]]) {
      await due(d.id);
      expect(await noticeOf(d.id)).toHaveLength(1);
      await result(d.id, 'finished', 'retry', 'HTTP 503');
      expect(await row(d.id)).toMatchObject({ notice_attempts: attempt, notice_error: 'HTTP 503' });
      expect(minutesFromNow((await row(d.id)).notice_next_at)).toBeCloseTo(minutes, 0);
    }
    // O Flow recusa de vez: fica o motivo e a fila anda.
    await due(d.id);
    expect(await noticeOf(d.id)).toHaveLength(1);
    await result(d.id, 'finished', 'rejected', 'HTTP 409 ALREADY_FINISHED');
    expect(await row(d.id)).toMatchObject({ notice_attempts: 0, notice_next_at: null, notice_error: 'HTTP 409 ALREADY_FINISHED' });
    expect((await row(d.id)).finished_sent_at).not.toBeNull();
    await due(d.id);
    expect(await noticeOf(d.id)).toEqual([]);
    // Auditoria da venda: a entrega, o envio ao Flow, a nota, os avisos, a baixa e o motivo do último aviso.
    const audit = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_audit($1) AS a', [d.saleId])).rows[0].a);
    expect(audit.map((e) => e.kind)).toEqual(expect.arrayContaining([
      'sold', 'received', 'delivery', 'delivery_sent', 'nfce_emitted', 'nfce_authorized', 'flow_accepted', 'flow_finished',
      'flow_notice_error', 'delivery_settled',
    ]));
    expect(audit.find((e) => e.kind === 'flow_notice_error').data).toEqual({ error: 'HTTP 409 ALREADY_FINISHED' });
    expect(audit.find((e) => e.kind === 'delivery').data).toEqual({ mode: 'normal', on_delivery: true });
    // Em ordem de tempo; quem não vê as vendas da filial não vê a auditoria.
    expect(audit.map((e) => e.at)).toEqual([...audit.map((e) => e.at)].sort((x, y) => Date.parse(x) - Date.parse(y)));
    expect(await asUser(operator, async (c) => (await c.query('SELECT app.sale_audit($1) AS a', [d.saleId])).rows[0].a)).toBeNull();
  });

  it('na 24ª tentativa desiste; recusa sem motivo grava resposta fora do formato', async () => {
    const d = await deliverySale([['pix', 10]]);
    await markSent(d.id);
    await authorize(d.saleId);
    await ownerPool.query('UPDATE sale_delivery SET notice_attempts = 22 WHERE id = $1', [d.id]);
    expect(await noticeOf(d.id)).toHaveLength(1);
    await result(d.id, 'accepted', 'retry', 'network');
    expect(await row(d.id)).toMatchObject({ notice_attempts: 23, accepted_sent_at: null });
    await due(d.id);
    expect(await noticeOf(d.id)).toHaveLength(1);
    await result(d.id, 'accepted', 'retry', 'network');
    expect(await row(d.id)).toMatchObject({ notice_attempts: 0, notice_error: 'tentativas esgotadas', notice_next_at: null });
    expect((await row(d.id)).accepted_sent_at).not.toBeNull();

    const e = await deliverySale([['pix', 10]]);
    await markSent(e.id);
    await authorize(e.saleId);
    expect(await noticeOf(e.id)).toHaveLength(1);
    await result(e.id, 'accepted', 'rejected');
    expect(await row(e.id)).toMatchObject({ notice_error: 'invalid_response' });
  });

  it('chave recusada: pausa a filial 6 h sem gastar tentativa', async () => {
    const d = await deliverySale([['pix', 10]]);
    await markSent(d.id);
    await authorize(d.saleId);
    expect(await noticeOf(d.id)).toHaveLength(1);
    await result(d.id, 'accepted', 'unauthorized', 'HTTP 401');
    expect(await row(d.id)).toMatchObject({ notice_attempts: 0, notice_next_at: null, notice_error: 'HTTP 401', accepted_sent_at: null });
    const key = (await ownerPool.query('SELECT refused_until FROM branch_flow_key WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id])).rows[0];
    expect(minutesFromNow(key.refused_until)).toBeCloseTo(360, 0);
    expect(await noticeOf(d.id)).toEqual([]);
    await ownerPool.query('UPDATE branch_flow_key SET refused_until = now() - interval \'1 second\' WHERE branch_id = $1', [a.branch1.id]);
    expect(await noticeOf(d.id)).toHaveLength(1);
    // Deu certo: o motivo da falha anterior some (mesmo se vier um texto junto).
    await result(d.id, 'accepted', 'ok', 'HTTP 201');
    expect(await row(d.id)).toMatchObject({ notice_error: null });
  });

  it('sem nota autorizada vai só a finalizada; depois dela, a aceita não vai mais', async () => {
    const d = await deliverySale([['cash', 23]], { payment_on_delivery: true, change_for: '50.00' });
    await markSent(d.id);
    expect(await noticeOf(d.id)).toEqual([]);
    expect(codes(await settle(d.id, [{ method: 'cash', amount: '23.00' }]))).toEqual([['applied', null]]);
    const [finished] = await noticeOf(d.id);
    expect(finished).toMatchObject({ out_status: 'finished' });
    await result(d.id, 'finished', 'ok');
    expect(await row(d.id)).toMatchObject({ accepted_sent_at: null });
    await authorize(d.saleId);
    await due(d.id);
    expect(await noticeOf(d.id)).toEqual([]);
  });

  it('venda cancelada, entrega fora do Flow, filial sem chave ou excluída: nada a avisar', async () => {
    const cancelled = await deliverySale([['pix', 10]]);
    await markSent(cancelled.id);
    await authorize(cancelled.saleId);
    await ownerPool.query("UPDATE sale_delivery SET status = 'cancel_pending' WHERE id = $1", [cancelled.id]);
    const failed = await deliverySale([['pix', 10]]);
    await ownerPool.query("UPDATE sale_delivery SET status = 'failed' WHERE id = $1", [failed.id]);
    await authorize(failed.saleId);
    const deleted = await deliverySale([['pix', 10]]);
    await markSent(deleted.id);
    await authorize(deleted.saleId);
    await ownerPool.query('UPDATE sale_delivery SET deleted_at = now() WHERE id = $1', [deleted.id]);
    const claimed = (await noticeClaim()).map((r) => r.out_id);
    expect(claimed).not.toContain(cancelled.id);
    expect(claimed).not.toContain(failed.id);
    expect(claimed).not.toContain(deleted.id);
    // Sem chave da filial: espera a chave.
    const keyless = await deliverySale([['pix', 10]]);
    await markSent(keyless.id);
    await authorize(keyless.saleId);
    await ownerPool.query('UPDATE branch_flow_key SET deleted_at = now() WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
    expect(await noticeOf(keyless.id)).toEqual([]);
    await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'flw_v2b']));
    expect(await noticeOf(keyless.id)).toHaveLength(1);
    await result(keyless.id, 'accepted', 'ok');
  });

  it('resultado fora do formato, entrega desconhecida e quem não é a rotina do Flow', async () => {
    const d = await deliverySale([['pix', 10]]);
    for (const [s, outcome, error] of [
      [null, 'ok', null], ['delivered', 'ok', null], ['accepted', null, null], ['accepted', 'talvez', null], ['accepted', 'retry', 'deu ruim'],
      ['accepted', 'ok', 'deu ruim'],
    ]) {
      await expect(result(d.id, s, outcome, error)).rejects.toSatisfy(hasCode('FA673'));
    }
    await expect(result(uuidV7(), 'accepted', 'ok')).rejects.toSatisfy(hasCode('FA006'));
    await ownerPool.query('UPDATE sale_delivery SET deleted_at = now() WHERE id = $1', [d.id]);
    await expect(result(d.id, 'accepted', 'ok')).rejects.toSatisfy(hasCode('FA006'));
    for (const [sql, params] of [
      ['SELECT * FROM app.flow_notice_claim(10)', []],
      ["SELECT app.flow_notice_result($1, 'accepted', 'ok', NULL)", [d.id]],
    ]) {
      await expect(asUser(a.admin, (c) => c.query(sql, params))).rejects.toSatisfy(hasCode('FA002'));
      await expect(run((c) => c.query("SELECT set_config('app.worker', 'catalog', true)"), (c) => c.query(sql, params)))
        .rejects.toSatisfy(hasCode('FA002'));
    }
    await expect(asUser(a.admin, (c) => c.query('SELECT app.flow_notice_due($1)', [d.id]))).rejects.toThrow(/permission denied/);
  });
});

describe('romaneio e entregador', () => {
  it('o aviso conta o romaneio; aviso sem romaneio mantém o que veio; aviso antigo não muda', async () => {
    const d = await deliverySale([['cash', 23]], { payment_on_delivery: true, change_for: '50.00' });
    await markSent(d.id);
    const t0 = new Date(Date.now() - 10 * 60_000);
    expect(await status(d.id, 'assigned', t0, { code: '  R-12 ', driver: 'Carlos Lima ' })).toBe(true);
    expect(await row(d.id)).toMatchObject({ flow_status: 'assigned', route_code: 'R-12', driver_name: 'Carlos Lima' });
    const t1 = new Date(t0.getTime() + 60_000);
    expect(await status(d.id, 'out_for_delivery', t1)).toBe(true);
    expect(await row(d.id)).toMatchObject({ flow_status: 'out_for_delivery', route_code: 'R-12', driver_name: 'Carlos Lima' });
    // Só o entregador trocou.
    expect(await status(d.id, 'out_for_delivery', new Date(t1.getTime() + 1000), { driver: 'Ana' })).toBe(true);
    expect(await row(d.id)).toMatchObject({ route_code: 'R-12', driver_name: 'Ana' });
    // Aviso mais antigo: nada muda, nem o romaneio.
    expect(await status(d.id, 'assigned', t0, { code: 'R-99', driver: 'Zé' })).toBe(true);
    expect(await row(d.id)).toMatchObject({ flow_status: 'out_for_delivery', route_code: 'R-12', driver_name: 'Ana' });
    // Em branco vale como não informado.
    expect(await status(d.id, 'delivered', new Date(), { code: '   ', driver: null })).toBe(true);
    expect(await row(d.id)).toMatchObject({ flow_status: 'delivered', route_code: 'R-12', driver_name: 'Ana' });

    // O caixa e a retaguarda mostram.
    const listed = (await asTerminal(a.terminal1, async (c) => (await c.query('SELECT app.pdv_deliveries() AS r')).rows[0].r)).deliveries
      .find((x) => x.id === d.id);
    expect(listed).toMatchObject({ route_code: 'R-12', driver_name: 'Ana', flow_status: 'delivered' });
    await ownerPool.query("UPDATE sale_delivery SET notice_error = 'HTTP 503' WHERE id = $1", [d.id]);
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS r', [d.saleId])).rows[0].r);
    expect(detail).toMatchObject({ route_code: 'R-12', driver_name: 'Ana', accepted_sent_at: null, finished_sent_at: null, notice_error: 'HTTP 503' });
  });

  it('romaneio fora do formato é recusado; entrega de outra filial ou fora do Flow não é achada', async () => {
    const d = await deliverySale([['pix', 10]]);
    for (const route of [[1], 'R-1', { code: 12 }, { driver: true }, { code: 'R'.repeat(41) }, { driver: 'a'.repeat(121) }]) {
      await expect(status(d.id, 'assigned', new Date(), route)).rejects.toSatisfy(hasCode('FA673'));
    }
    await expect(status(d.id, 'assigned', new Date(), { code: 'R'.repeat(40), driver: 'a'.repeat(120) })).resolves.toBe(false);
    await expect(status(d.id, 'roubada', new Date())).rejects.toSatisfy(hasCode('FA673'));
    await markSent(d.id);
    expect(await status(d.id, 'assigned', new Date(), { code: 'R'.repeat(40), driver: 'a'.repeat(120) })).toBe(true);
    expect(await asWorker(async (c) => (await c.query('SELECT app.flow_delivery_status($1, $2, $3, now(), NULL) AS r', [a.branch2.id, d.id, 'assigned'])).rows[0].r))
      .toBe(false);
  });
});
