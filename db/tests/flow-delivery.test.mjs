import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Etapa 9 (9F-3a): chave do Flow por filial e a fila de envio das entregas (criar e cancelar no
// Flow), com reserva, novas tentativas, recusa, chave recusada, fila antiga e cancelamento no ar.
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
const push = (entries, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
let saleNumber = 800000 + randomInt(90000);
const sale = () => {
  saleNumber += 1;
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: iso(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 2, unit_price: 10, discount: 0, total: 20 }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 20 }], subtotal: 20, discount_total: 0, total: 20,
  };
};
/** Venda com entrega na fila; devolve o id da entrega. */
async function queued(extra = {}) {
  const sold = sale();
  await push([['sale', sold], ['sale_delivery', { sale_id: sold.id, address: 'Rua das Flores, 10 - Centro', contact_name: 'Joana', phone: '41999990000', note: 'Portão azul', ...extra }]]);
  const row = (await ownerPool.query('SELECT id FROM sale_delivery WHERE sale_id = $1', [sold.id])).rows[0];
  return { saleId: sold.id, id: row.id, code: null };
}
const deliveryRow = async (id) => (await ownerPool.query('SELECT * FROM sale_delivery WHERE id = $1', [id])).rows[0];
const claim = (limit = 100) => asWorker(async (c) => (await c.query('SELECT * FROM app.flow_delivery_claim($1)', [limit])).rows);
const result = (id, action, outcome, externalId = null, error = null) =>
  asWorker((c) => c.query('SELECT app.flow_delivery_result($1, $2, $3, $4, $5)', [id, action, outcome, externalId, error]));
const setKey = (user, branch, prefix = 'flw_loja1') => asUser(user, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [branch.id, randomBytes(48), prefix]));
const cancelSale = (saleId) => ownerPool.query("UPDATE sale SET canceled_at = now(), cancel_reason = 'Cliente desistiu da compra' WHERE id = $1", [saleId]);
/** A reserva e a espera vencem, como se o tempo tivesse passado. */
const due = (id) => ownerPool.query('UPDATE sale_delivery SET locked_until = NULL, next_attempt_at = now() WHERE id = $1', [id]);
const mine = (rows, id) => rows.filter((row) => row.out_id === id);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  product = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Dipirona ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return { id: rows[0].id, name: (await c.query('SELECT display_name FROM product WHERE id = $1', [rows[0].id])).rows[0].display_name };
  });
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
});
afterAll(closePools);

describe('chave do Flow por filial', () => {
  it('quem tem flow.manage cadastra, troca e tira; a tela mostra só o começo e a fila', async () => {
    await setKey(a.admin, a.branch2, 'flw_antiga');
    await setKey(a.admin, a.branch2, 'flw_nova');
    const rows = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows);
    expect(rows.find((r) => r.branch_id === a.branch2.id)).toMatchObject({ key_prefix: 'flw_nova', refused_until: null, waiting: 0, failed: 0 });
    expect(rows.find((r) => r.branch_id === b.branch1.id)).toBeUndefined();
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM branch_flow_key WHERE branch_id = $1', [a.branch2.id])).rows[0].n).toBe(2);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM branch_flow_key WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch2.id])).rows[0].n).toBe(1);
    await asUser(a.admin, (c) => c.query('SELECT app.clear_branch_flow_key($1)', [a.branch2.id]));
    const after = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows);
    expect(after.find((r) => r.branch_id === a.branch2.id).key_prefix).toBeNull();
    // A aplicação não lê a tabela da chave.
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM branch_flow_key')).rows[0].n)).toBe(0);
  });

  it('sem a permissão, de outro grupo ou com prefixo inválido não grava', async () => {
    await expect(setKey(operator, a.branch1)).rejects.toSatisfy(hasCode('FA002'));
    expect(await asUser(operator, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows)).toEqual([]);
    await expect(setKey(b.admin, a.branch1)).rejects.toSatisfy(hasCode('FA006'));
    await expect(asUser(b.admin, (c) => c.query('SELECT app.clear_branch_flow_key($1)', [a.branch1.id]))).rejects.toSatisfy(hasCode('FA006'));
    await expect(setKey(a.admin, a.branch2, 'cat_errada')).rejects.toSatisfy(hasCode('FA669'));
    await expect(asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch2.id, randomBytes(10), 'flw_x']))).rejects.toSatisfy(hasCode('FA669'));
    // A permissão nova existe e o Administrador a tem por ser de sistema.
    expect((await ownerPool.query("SELECT module, name FROM permission WHERE code = 'flow.manage'")).rows).toEqual([
      { module: 'Administração', name: 'Configurar a integração com o Flow' },
    ]);
  });
});

describe('fila de envio para o Flow', () => {
  beforeAll(async () => {
    await setKey(a.admin, a.branch1);
  });

  it('só a rotina do Flow reserva e grava o resultado', async () => {
    await expect(asUser(a.admin, (c) => c.query('SELECT * FROM app.flow_delivery_claim(10)'))).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, (c) => c.query("SELECT app.flow_delivery_result($1, 'create', 'ok', 'X', NULL)", [uuidV7()]))).rejects.toSatisfy(hasCode('FA002'));
    await expect(run((c) => c.query("SELECT set_config('app.worker', 'catalog', true)"), (c) => c.query('SELECT * FROM app.flow_delivery_claim(10)')))
      .rejects.toSatisfy(hasCode('FA002'));
  });

  it('reserva a entrega com o que vai ao Flow; ok vira enviada com o número do Flow', async () => {
    const d = await queued();
    const [row] = mine(await claim(), d.id);
    expect(row).toMatchObject({ out_branch_id: a.branch1.id, out_action: 'create', out_external_id: null });
    expect(row.out_key).toBeInstanceOf(Buffer);
    const code = (await ownerPool.query('SELECT code, total::text AS total FROM sale WHERE id = $1', [d.saleId])).rows[0];
    expect(row.out_payload).toMatchObject({
      id: d.id,
      sale: { code: code.code, total: '20.00', items: [{ description: product.name, quantity: '2' }] },
      recipient: { name: 'Joana', phone: '41999990000' }, address: 'Rua das Flores, 10 - Centro', note: 'Portão azul',
      paid: true, amount_to_collect: '0.00',
    });
    expect(typeof row.out_payload.sale.sold_at).toBe('string');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'pending', attempts: 1 });
    expect((await deliveryRow(d.id)).locked_until).not.toBeNull();
    // Reservada: a próxima rodada não pega de novo.
    expect(mine(await claim(), d.id)).toEqual([]);
    await result(d.id, 'create', 'ok', 'ENT-77');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'sent', external_id: 'ENT-77', locked_until: null, last_error: null });
    expect((await deliveryRow(d.id)).sent_at).not.toBeNull();
    // Já enviada: não volta para a fila.
    await due(d.id);
    expect(mine(await claim(), d.id)).toEqual([]);
  });

  it('sem contato nem observação, esses campos não vão; filial sem chave não envia', async () => {
    const d = await queued({ contact_name: null, phone: null, note: null });
    const [row] = mine(await claim(), d.id);
    expect(row.out_payload.recipient).toEqual({});
    expect(row.out_payload).not.toHaveProperty('note');
    await result(d.id, 'create', 'ok', 'ENT-78');
    // Filial sem chave: a entrega fica esperando, sem gastar tentativa.
    await ownerPool.query("UPDATE branch_flow_key SET deleted_at = now() WHERE branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
    try {
      const e = await queued();
      expect(mine(await claim(), e.id)).toEqual([]);
      expect(await deliveryRow(e.id)).toMatchObject({ status: 'pending', attempts: 0 });
    } finally {
      await setKey(a.admin, a.branch1);
    }
  });

  it('falha passageira espera cada vez mais; na 48ª tentativa fica recusada', async () => {
    const d = await queued();
    mine(await claim(), d.id);
    await result(d.id, 'create', 'retry', null, 'HTTP 503');
    let row = await deliveryRow(d.id);
    expect(row).toMatchObject({ status: 'pending', attempts: 1, last_error: 'HTTP 503', locked_until: null });
    const waited = (r) => (new Date(r.next_attempt_at) - Date.now()) / 60000;
    expect(waited(row)).toBeGreaterThan(0.5);
    expect(waited(row)).toBeLessThan(1.5);
    expect(mine(await claim(), d.id)).toEqual([]);
    for (const [attempt, minutes] of [[2, 2], [3, 5], [4, 15], [5, 30], [6, 60], [7, 60]]) {
      await due(d.id);
      expect(mine(await claim(), d.id)).toHaveLength(1);
      await result(d.id, 'create', 'retry', null, 'timeout');
      row = await deliveryRow(d.id);
      expect(row.attempts).toBe(attempt);
      expect(waited(row)).toBeGreaterThan(minutes - 0.5);
      expect(waited(row)).toBeLessThan(minutes + 0.5);
    }
    await ownerPool.query('UPDATE sale_delivery SET attempts = 47 WHERE id = $1', [d.id]);
    await due(d.id);
    mine(await claim(), d.id);
    await result(d.id, 'create', 'retry', null, 'network');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'failed', attempts: 48, last_error: 'network' });
  });

  it('reserva vencida depois da última tentativa fecha como esgotada', async () => {
    const d = await queued();
    await ownerPool.query("UPDATE sale_delivery SET attempts = 48, locked_until = now() - interval '1 minute' WHERE id = $1", [d.id]);
    expect(mine(await claim(), d.id)).toEqual([]);
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'failed', last_error: 'tentativas esgotadas', locked_until: null });
    // Reserva ainda valendo: não fecha.
    const busy = await queued();
    await ownerPool.query("UPDATE sale_delivery SET attempts = 48, locked_until = now() + interval '1 minute' WHERE id = $1", [busy.id]);
    await claim();
    expect((await deliveryRow(busy.id)).status).toBe('pending');
  });

  it('recusa definitiva guarda o motivo curto; resposta fora do formato é recusada', async () => {
    const d = await queued();
    mine(await claim(), d.id);
    for (const [action, outcome, ext, err] of [
      ['create', 'ok', null, null], ['create', 'ok', '', null], ['create', 'ok', 'x'.repeat(101), null], ['create', 'ok', 'A\nB', null],
      ['other', 'ok', 'X', null], ['create', 'maybe', null, null], [null, 'ok', 'X', null], ['create', null, null, null],
      ['create', 'rejected', null, 'HTTP 422 invalid'], ['create', 'rejected', null, 'Rua das Flores'], ['create', 'rejected', null, 'HTTP 42'],
    ]) {
      await expect(result(d.id, action, outcome, ext, err)).rejects.toSatisfy(hasCode('FA673'));
    }
    await expect(result(uuidV7(), 'create', 'ok', 'X')).rejects.toSatisfy(hasCode('FA006'));
    await result(d.id, 'create', 'rejected', null, 'HTTP 422 INVALID_ADDRESS');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'failed', last_error: 'HTTP 422 INVALID_ADDRESS', locked_until: null, external_id: null });
    // Sem motivo: fica o genérico.
    const e = await queued();
    mine(await claim(), e.id);
    await result(e.id, 'create', 'rejected');
    expect((await deliveryRow(e.id)).last_error).toBe('invalid_response');
    const rows = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows);
    expect(rows.find((r) => r.branch_id === a.branch1.id).failed).toBeGreaterThanOrEqual(2);
  });

  it('chave recusada pelo Flow para a filial por 6 h sem gastar a tentativa', async () => {
    const d = await queued();
    mine(await claim(), d.id);
    await result(d.id, 'create', 'unauthorized', null, 'HTTP 401');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'pending', attempts: 0, last_error: 'HTTP 401', locked_until: null });
    const keys = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows);
    const refused = keys.find((r) => r.branch_id === a.branch1.id).refused_until;
    expect((new Date(refused) - Date.now()) / 3600000).toBeGreaterThan(5.9);
    expect(mine(await claim(), d.id)).toEqual([]);
    // Recusa vencida: a tela não mostra mais.
    await ownerPool.query("UPDATE branch_flow_key SET refused_until = now() - interval '1 minute' WHERE branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
    const expired = await asUser(a.admin, async (c) => (await c.query('SELECT * FROM app.branch_flow_keys()')).rows);
    expect(expired.find((r) => r.branch_id === a.branch1.id).refused_until).toBeNull();
    // Chave nova: volta a enviar; o erro anterior sai.
    await setKey(a.admin, a.branch1);
    expect(mine(await claim(), d.id)).toHaveLength(1);
    await result(d.id, 'create', 'ok', 'ENT-80');
    expect((await deliveryRow(d.id)).last_error).toBeNull();
  });

  it('venda cancelada depois do envio avisa o Flow; já entregue fica sem cancelar', async () => {
    const d = await queued();
    mine(await claim(), d.id);
    await result(d.id, 'create', 'ok', 'ENT-90');
    await cancelSale(d.saleId);
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'cancel_pending', attempts: 0, external_id: 'ENT-90' });
    const [row] = mine(await claim(), d.id);
    expect(row).toMatchObject({ out_action: 'cancel', out_external_id: 'ENT-90', out_payload: { reason: 'sale_cancelled' } });
    await result(d.id, 'cancel', 'retry', null, 'HTTP 502');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'cancel_pending', attempts: 1 });
    await due(d.id);
    mine(await claim(), d.id);
    await result(d.id, 'cancel', 'ok');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'cancel_sent', external_id: 'ENT-90', locked_until: null });

    const done = await queued();
    mine(await claim(), done.id);
    await result(done.id, 'create', 'ok', 'ENT-91');
    await cancelSale(done.saleId);
    mine(await claim(), done.id);
    await result(done.id, 'cancel', 'rejected', null, 'HTTP 409 ALREADY_DELIVERED');
    expect(await deliveryRow(done.id)).toMatchObject({ status: 'cancel_failed', last_error: 'HTTP 409 ALREADY_DELIVERED' });

    const exhausted = await queued();
    mine(await claim(), exhausted.id);
    await result(exhausted.id, 'create', 'ok', 'ENT-92');
    await cancelSale(exhausted.saleId);
    await ownerPool.query('UPDATE sale_delivery SET attempts = 47 WHERE id = $1', [exhausted.id]);
    mine(await claim(), exhausted.id);
    await result(exhausted.id, 'cancel', 'retry', null, 'timeout');
    expect(await deliveryRow(exhausted.id)).toMatchObject({ status: 'cancel_failed', last_error: 'timeout' });
  });

  it('venda cancelada enquanto o envio estava no ar: o Flow criou, então o cancelamento entra na fila', async () => {
    const d = await queued();
    mine(await claim(), d.id);
    await cancelSale(d.saleId);
    expect((await deliveryRow(d.id)).status).toBe('cancelled');
    await result(d.id, 'create', 'ok', 'ENT-95');
    expect(await deliveryRow(d.id)).toMatchObject({ status: 'cancel_pending', external_id: 'ENT-95', attempts: 0, locked_until: null });
    expect(mine(await claim(), d.id)[0]).toMatchObject({ out_action: 'cancel', out_external_id: 'ENT-95' });

    // O Flow recusou ou deu erro: continua só cancelada, sem reserva.
    const e = await queued();
    mine(await claim(), e.id);
    await cancelSale(e.saleId);
    await result(e.id, 'create', 'retry', null, 'timeout');
    expect(await deliveryRow(e.id)).toMatchObject({ status: 'cancelled', locked_until: null, external_id: null });
    // Resultado de cancelamento para entrega que não espera cancelamento: só solta a reserva.
    await result(e.id, 'cancel', 'ok');
    expect((await deliveryRow(e.id)).status).toBe('cancelled');
  });

  it('fila antiga: entregas de mais de 24 h antes da primeira chave da filial não vão', async () => {
    const first = (await ownerPool.query('SELECT min(created_at) AS t FROM branch_flow_key WHERE branch_id = $1', [a.branch1.id])).rows[0].t;
    // A data de criação não muda depois: a entrega já nasce com ela.
    const createdAt = async (hours) => {
      const sold = sale();
      await push([['sale', sold]]);
      const { rows } = await ownerPool.query(
        `INSERT INTO sale_delivery (economic_group_id, branch_id, sale_id, address, created_at)
         VALUES ($1, $2, $3, 'Rua das Flores, 10', $4::timestamptz - make_interval(hours => $5)) RETURNING id`,
        [a.group.id, a.branch1.id, sold.id, first, hours],
      );
      return { id: rows[0].id };
    };
    const old = await createdAt(25);
    const recent = await createdAt(23);
    const rows = await claim();
    expect(mine(rows, old.id)).toEqual([]);
    expect(mine(rows, recent.id)).toHaveLength(1);
    expect(await deliveryRow(old.id)).toMatchObject({ status: 'failed', last_error: 'fila antiga', attempts: 0 });
  });

  it('o lote respeita o limite', async () => {
    const list = [await queued(), await queued(), await queued()];
    const rows = await claim(2);
    expect(rows.length).toBeLessThanOrEqual(2);
    for (const d of list) await due(d.id);
    expect((await claim(1)).length).toBeLessThanOrEqual(1);
  });
});
