import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Contrato v3: a fila de avisos dos pedidos (em separação, alteração, pronto, cancelado) vai ao Flow
// pela rotina: reserva na ordem de cada pedido, resultado com novas tentativas, desistência e pausa.
let a;
let product;
let key;

const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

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
const claim = (limit = 100, worker) => asWorker(async (c) => (await c.query('SELECT * FROM app.channel_notice_claim($1)', [limit])).rows, worker);
const result = (id, outcome, error = null) => asWorker((c) => c.query('SELECT app.channel_notice_result($1, $2, $3)', [id, outcome, error]));
const notice = async (id) => (await ownerPool.query('SELECT * FROM channel_order_notice WHERE id = $1', [id])).rows[0];
const minutesFromNow = (date) => (new Date(date).getTime() - Date.now()) / 60000;
// Fora da vez: os avisos dos testes anteriores não atrapalham.
const park = () => ownerPool.query("UPDATE channel_order_notice SET next_attempt_at = now() + interval '1 day' WHERE status = 'pending'");

async function order(branch = a.branch1.id) {
  const created = await asWorker(async (c) => (await c.query('SELECT app.flow_create_quote($1, $2::jsonb) AS r', [
    branch, JSON.stringify({ id: `FLW-${tag()}`, fulfillment: 'pickup', items: [{ barcode: product.barcode, quantity: '1' }] }),
  ])).rows[0].r);
  const q = (await ownerPool.query('SELECT * FROM quote WHERE id = $1', [created.id])).rows[0];
  return q;
}
async function queue(q, kind, payload = {}) {
  const { rows } = await ownerPool.query(
    'INSERT INTO channel_order_notice (economic_group_id, branch_id, quote_id, kind, payload) VALUES ($1, $2, $3, $4, $5) RETURNING id',
    [q.economic_group_id, q.branch_id, q.id, kind, JSON.stringify({ source: 'flow', order_id: q.external_id, quote_code: q.code, ...payload })],
  );
  return rows[0].id;
}

beforeAll(async () => {
  ({ a } = await createFixtures());
  const barcode = gtin();
  const id = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode })]);
    await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, 10]);
    return rows[0].id;
  });
  product = { id, barcode };
  key = randomBytes(48);
  await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, key, 'flw_v3']));
});
afterAll(closePools);

describe('reserva', () => {
  it('na ordem de cada pedido, só do Flow com chave; empurra 5 minutos e conta a tentativa', async () => {
    await park();
    const q = await order();
    const first = await queue(q, 'separating');
    const second = await queue(q, 'change', { change_id: '019a0000-0000-7000-8000-000000000001', total_after: 9 });
    const other = await order();
    const third = await queue(other, 'cancelled', { reason: 'Produto em falta' });
    // Filial sem chave do Flow: fica na fila.
    const noKey = await order(a.branch2.id);
    const waiting = await queue(noKey, 'ready');

    await expect(claim(10, 'outro')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, (c) => c.query('SELECT * FROM app.channel_notice_claim(10)'))).rejects.toSatisfy(hasCode('FA002'));
    const batch = await claim();
    expect(batch.map((r) => r.out_id).sort()).toEqual([first, third].sort());
    const row = batch.find((r) => r.out_id === first);
    expect(row).toMatchObject({ out_branch_id: a.branch1.id, out_order_id: q.external_id, out_kind: 'separating', out_payload: { quote_code: q.code } });
    expect(Buffer.compare(row.out_key, key)).toBe(0);
    expect(batch.find((r) => r.out_id === third).out_payload).toEqual({ quote_code: other.code, reason: 'Produto em falta' });
    const claimed = await notice(first);
    expect(claimed.attempts).toBe(1);
    expect(minutesFromNow(claimed.next_attempt_at)).toBeCloseTo(5, 0);
    // Reservados não voltam; o segundo do pedido espera o primeiro.
    expect(await claim()).toEqual([]);
    await result(first, 'ok');
    expect(await notice(first)).toMatchObject({ status: 'sent', last_error: null });
    expect((await notice(first)).sent_at).not.toBeNull();
    const next = await claim();
    expect(next.map((r) => [r.out_id, r.out_kind, r.out_payload])).toEqual([
      [second, 'change', { quote_code: q.code, change_id: '019a0000-0000-7000-8000-000000000001', total_after: 9 }],
    ]);
    expect((await notice(waiting)).attempts).toBe(0);
  });

  it('o limite fica entre 1 e 100', async () => {
    await park();
    const q = await order();
    const ids = [];
    for (let i = 0; i < 3; i += 1) ids.push(await queue(await order(), 'separating'));
    expect(await claim(0)).toHaveLength(1);
    expect(await claim(null)).toHaveLength(2);
    await queue(q, 'separating');
  });
});

describe('resultado', () => {
  it('nova tentativa em 1, 5, 15 minutos e de hora em hora; na 24ª desiste', async () => {
    await park();
    const id = await queue(await order(), 'ready');
    for (const [attempts, minutes] of [[1, 1], [2, 5], [3, 15], [4, 60]]) {
      await ownerPool.query('UPDATE channel_order_notice SET attempts = $2 WHERE id = $1', [id, attempts]);
      await result(id, 'retry', 'HTTP 503');
      const row = await notice(id);
      expect([row.status, row.last_error]).toEqual(['pending', 'HTTP 503']);
      expect(minutesFromNow(row.next_attempt_at)).toBeCloseTo(minutes, 0);
    }
    await ownerPool.query('UPDATE channel_order_notice SET attempts = 23 WHERE id = $1', [id]);
    await result(id, 'retry', 'timeout');
    expect((await notice(id)).status).toBe('pending');
    await ownerPool.query('UPDATE channel_order_notice SET attempts = 24 WHERE id = $1', [id]);
    await result(id, 'retry', 'timeout');
    expect(await notice(id)).toMatchObject({ status: 'failed', last_error: 'tentativas esgotadas', sent_at: null });
    // Já resolvido: não aceita outro resultado.
    await expect(result(id, 'ok')).rejects.toSatisfy(hasCode('FA006'));
  });

  it('recusa desiste com o motivo; chave recusada pausa a filial sem gastar tentativa', async () => {
    await park();
    const refused = await queue(await order(), 'ready');
    await result(refused, 'rejected', 'HTTP 422 ORDER_CLOSED');
    expect(await notice(refused)).toMatchObject({ status: 'failed', last_error: 'HTTP 422 ORDER_CLOSED' });
    const plain = await queue(await order(), 'ready');
    await result(plain, 'rejected');
    expect((await notice(plain)).last_error).toBe('invalid_response');

    const paused = await queue(await order(), 'ready');
    expect((await claim()).map((r) => r.out_id)).toEqual([paused]);
    await result(paused, 'unauthorized', 'HTTP 401');
    const row = await notice(paused);
    expect([row.status, row.attempts, row.last_error]).toEqual(['pending', 0, 'HTTP 401']);
    const k = (await ownerPool.query('SELECT refused_until FROM branch_flow_key WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id])).rows[0];
    expect(minutesFromNow(k.refused_until)).toBeCloseTo(360, 0);
    expect(await claim()).toEqual([]);
    await ownerPool.query("UPDATE branch_flow_key SET refused_until = now() - interval '1 second' WHERE branch_id = $1", [a.branch1.id]);
    expect((await claim()).map((r) => r.out_id)).toEqual([paused]);
    await result(paused, 'ok');
  });

  it('resultado fora do formato, aviso desconhecido ou fora da rotina: recusa', async () => {
    await park();
    const id = await queue(await order(), 'ready');
    for (const [outcome, error] of [[null, null], ['talvez', null], ['retry', 'HTTP 5000'], ['retry', 'erro qualquer'], ['ok', 'HTTP 200 x']]) {
      await expect(result(id, outcome, error)).rejects.toSatisfy(hasCode('FA673'));
    }
    await expect(result('019a0000-0000-7000-8000-000000000001', 'ok')).rejects.toSatisfy(hasCode('FA006'));
    await expect(asWorker((c) => c.query('SELECT app.channel_notice_result($1, $2, $3)', [id, 'ok', null]), 'outro')).rejects.toSatisfy(hasCode('FA002'));
    await result(id, 'ok', 'HTTP 200');
    expect((await notice(id)).status).toBe('sent');
  });
});
