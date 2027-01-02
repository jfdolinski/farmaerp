import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Suri Contador ligado à central: o código vira chave, o celular manda os números e a saúde dele, e o
// Painel cruza com as vendas só do tempo em que havia celular contando.

function uuidV7() {
  const bytes = randomBytes(16);
  bytes.writeUIntBE(Date.now(), 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

let a;
let b;
let session;
beforeAll(async () => {
  ({ a, b } = await createFixtures());
  session = uuidV7();
  await ownerPool.query(
    `INSERT INTO cash_session (id, economic_group_id, branch_id, terminal_id, opened_by, opened_at, opening_float)
     VALUES ($1, $2, $3, $4, $5, '2026-12-15T09:00:00Z', 0)`, [session, a.group.id, a.branch1.id, a.terminal1.id, a.admin.id]);
});
afterAll(closePools);

const hash = (value) => createHash('sha256').update(value).digest('hex');
const as = (user, sql, params) => asUser(user.id, async (client) => (await client.query(sql, params)).rows);
const create = async (user, branch, name = 'balcão') => {
  const code = randomBytes(8).toString('hex');
  await as(user, 'SELECT app.create_counter_link($1, $2, $3)', [branch.id, name, hash(code)]);
  return code;
};
const redeem = async (code) => {
  const token = randomBytes(32).toString('base64url');
  const { rows: [{ x }] } = await appPool.query('SELECT app.redeem_counter_link($1, $2, $3) AS x', [hash(code), hash(token), '0.2.0']);
  return { token, ...x };
};
const send = async (token, data = {}) =>
  (await appPool.query('SELECT app.record_counter_data($1, $2) AS ok', [hash(token), JSON.stringify({
    sentAt: new Date().toISOString(), appVersion: '0.2.0', station: 'desk', counting: true, waiting: 1, staff: 2,
    battery: 80, charging: true, temperature: 36.4, rate: 3, events: [], slots: [], ...data,
  })])).rows[0].ok;
const devices = (user) => as(user, 'SELECT * FROM v_counter_device ORDER BY created_at DESC');
const panel = async (user, from, to, filters = {}) =>
  (await as(user, 'SELECT app.dashboard_counter($1, $2, $3) AS x', [from, to, JSON.stringify(filters)]))[0].x;
const event = (kind, at, waited, staff) => ({ id: uuidV7(), kind, at, waited, staff });
let number = 700;
const sale = (at, total, canceled = false) => {
  number += 1;
  return ownerPool.query(
    `INSERT INTO sale (economic_group_id, branch_id, terminal_id, cash_session_id, number, code, sold_by, sold_at, subtotal, discount_total, total, canceled_at, cancel_reason)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 0, $9, $10, $11)`,
    [a.group.id, a.branch1.id, a.terminal1.id, session, number, `1-${String(number).padStart(6, '0')}`, a.admin.id, at, total,
      canceled ? at : null, canceled ? 'venda cancelada no teste' : null]);
};

describe('Suri Contador na central', () => {
  it('o código liga uma vez só, na filial de quem pode; vencido ou errado não vale', async () => {
    const code = await create(a.admin, a.branch1);
    expect((await devices(a.admin))[0]).toMatchObject({ name: 'BALCÃO', connectivity: 'pending', branch_id: a.branch1.id });
    const linked = await redeem(code);
    expect(linked).toMatchObject({ name: 'BALCÃO', branch: a.branch1.name });
    await expect(redeem(code)).rejects.toSatisfy(hasCode('FA474'));
    await expect(redeem('errado')).rejects.toSatisfy(hasCode('FA474'));
    const old = await create(a.admin, a.branch1, 'VENCIDO');
    await ownerPool.query("UPDATE counter_device SET code_expires_at = now() - interval '1 second' WHERE code_hash = $1", [hash(old)]);
    await expect(redeem(old)).rejects.toSatisfy(hasCode('FA474'));
    expect((await devices(a.admin)).map((d) => d.name)).not.toContain('VENCIDO');

    await expect(create(a.oneBranchUser, a.branch1)).rejects.toSatisfy(hasCode('FA002'));
    await expect(create(a.admin, b.branch1)).rejects.toSatisfy(hasCode('FA002'));
    await expect(create(a.admin, a.branch1, '   ')).rejects.toSatisfy(hasCode('FA477'));
    await expect(as(a.admin, 'SELECT token_hash FROM counter_device')).rejects.toThrow(/permiss/);
    expect(await devices(b.admin)).toEqual([]);
  });

  it('situação: contando, ligado sem contar e offline, com bateria, temperatura e o pior das últimas 24 horas', async () => {
    const { token } = await redeem(await create(a.admin, a.branch2, 'SAÚDE'));
    const mine = async () => (await devices(a.admin)).find((d) => d.name === 'SAÚDE');
    expect(await mine()).toMatchObject({ connectivity: 'offline', battery_percent: null, max_temperature_24h: null });
    const at = new Date().toISOString();
    await send(token, { slots: [{ station: 'desk', at, seconds: 60, battery: 80, temperature: 46.5 }] });
    await send(token, { battery: 55, charging: false, temperature: 41.2, slots: [{ station: 'desk', at, seconds: 120, battery: 55, temperature: 41.2 }] });
    expect(await mine()).toMatchObject({
      connectivity: 'counting', battery_percent: 55, is_charging: false, temperature: '41.2', frame_rate: '3.0',
      max_temperature_24h: '46.5', min_battery_24h: 55, app_version: '0.2.0', station: 'desk',
    });
    await send(token, { counting: false });
    expect((await mine()).connectivity).toBe('idle');
    await ownerPool.query("UPDATE counter_device SET last_seen_at = now() - interval '4 minutes' WHERE name = 'SAÚDE'");
    expect((await mine()).connectivity).toBe('offline');
  });

  it('cruza com as vendas só do tempo contado; reenviar não conta de novo; venda cancelada fica fora', async () => {
    const { token } = await redeem(await create(a.admin, a.branch1, 'CRUZAMENTO'));
    // 15/12/2026, das 10h às 10h20 em Brasília.
    const data = {
      events: [
        event('attended', '2026-12-15T13:02:00Z', 20), event('attended', '2026-12-15T13:05:00Z', 40),
        event('walked_out', '2026-12-15T13:12:00Z', 90, 'busy'), event('unknown', '2026-12-15T13:13:00Z'),
      ],
      slots: [
        { station: 'desk', at: '2026-12-15T13:00:30Z', seconds: 600 }, { station: 'desk', at: '2026-12-15T13:10:10Z', seconds: 300 },
      ],
    };
    await send(token, data);
    await send(token, data);
    // Menos tempo do que já se sabia não apaga o que foi contado.
    await send(token, { slots: [{ station: 'desk', at: '2026-12-15T13:10:10Z', seconds: 100 }] });
    await sale('2026-12-15T13:04:00Z', 50);
    await sale('2026-12-15T13:19:59Z', 30);
    await sale('2026-12-15T13:06:00Z', 99, true);
    // Fora do tempo contado: antes e depois.
    await sale('2026-12-15T12:59:59Z', 70);
    await sale('2026-12-15T13:20:00Z', 70);

    const day = await panel(a.admin, '2026-12-15', '2026-12-15', { branch: a.branch1.id });
    expect(day.total).toMatchObject({
      arrived: 4, attended: 2, walked_out: 1, unknown: 1, wait_avg: 50, wait_max: 90, sales: 2, revenue: 80, seconds: 900, entered: 0, door_sales: 0,
    });
    expect(day.hours).toEqual([expect.objectContaining({ hour: 10, arrived: 4, sales: 2 })]);
    expect(day.days).toEqual([expect.objectContaining({ day: '2026-12-15', attended: 2 })]);
    expect(day.branches).toEqual([expect.objectContaining({ branch_id: a.branch1.id, walked_out: 1 })]);
    expect(day.reasons).toEqual({ none: 0, busy: 1, free: 0 });
    expect(day.walk_outs).toEqual([expect.objectContaining({ waited: 90, staff: 'busy', device: 'CRUZAMENTO', branch: a.branch1.name })]);
    expect(day.devices.find((d) => d.name === 'CRUZAMENTO')).toMatchObject({ state: 'counting', waiting: 1, staff: 2 });

    const empty = await panel(a.admin, '2026-12-16', '2026-12-16');
    expect(empty).toMatchObject({ total: { arrived: 0, sales: 0, wait_avg: null }, hours: [], days: [], walk_outs: [] });
    expect((await panel(b.admin, '2026-12-15', '2026-12-15')).total.arrived).toBe(0);
    await expect(panel(a.admin, '2026-12-16', '2026-12-15')).rejects.toSatisfy(hasCode('FA620'));
    await expect(panel(a.admin, '2026-12-15', '2026-12-15', { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(panel(a.oneBranchUser, '2026-12-15', '2026-12-15')).rejects.toSatisfy(hasCode('FA002'));
  });

  it('a porta tem contas próprias e não entra no balcão', async () => {
    const { token } = await redeem(await create(a.admin, a.branch1, 'PORTA'));
    await send(token, {
      station: 'door', waiting: null, staff: null,
      events: [event('entered', '2026-12-20T13:01:00Z'), event('entered', '2026-12-20T13:02:00Z'), event('left', '2026-12-20T13:03:00Z')],
      slots: [{ station: 'door', at: '2026-12-20T13:00:00Z', seconds: 500 }],
    });
    await sale('2026-12-20T13:04:00Z', 25);
    expect((await panel(a.admin, '2026-12-20', '2026-12-20')).total).toMatchObject({
      arrived: 0, sales: 0, seconds: 0, entered: 2, left: 1, door_sales: 1, door_seconds: 500,
    });
  });

  it('relógio do celular errado: vale a hora da central', async () => {
    const { token } = await redeem(await create(a.admin, a.branch2, 'RELÓGIO'));
    const wrong = Date.now() - 5 * 3_600_000;
    const moved = event('unknown', new Date(wrong - 60_000).toISOString());
    await send(token, { sentAt: new Date(wrong).toISOString(), events: [moved] });
    const { rows: [row] } = await ownerPool.query('SELECT extract(epoch FROM now() - happened_at) AS ago FROM counter_event WHERE id = $1', [moved.id]);
    expect(Number(row.ago)).toBeGreaterThan(55);
    expect(Number(row.ago)).toBeLessThan(120);
  });

  it('o que foi contado não muda; fora do formato é recusado; removido, a chave deixa de valer e os números ficam', async () => {
    const { token } = await redeem(await create(a.admin, a.branch1, 'REMOVIDO'));
    const kept = event('unknown', '2026-12-22T13:00:00Z');
    await send(token, { events: [kept] });
    await expect(ownerPool.query("UPDATE counter_event SET kind = 'attended' WHERE id = $1", [kept.id])).rejects.toThrow();
    await expect(send(token, { events: [event('walked_out', '2026-12-22T13:00:00Z')] })).rejects.toSatisfy(hasCode('FA476'));
    await expect(send(token, { battery: 101 })).rejects.toSatisfy(hasCode('FA476'));

    const { id } = (await devices(a.admin)).find((d) => d.name === 'REMOVIDO');
    const remove = (user) => as(user, 'SELECT app.remove_counter_device($1)', [id]);
    await expect(remove(b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(remove(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await remove(a.admin);
    expect(await send(token)).toBe(false);
    expect((await devices(a.admin)).map((d) => d.name)).not.toContain('REMOVIDO');
    expect((await panel(a.admin, '2026-12-22', '2026-12-22')).total.unknown).toBe(1);
  });
});
