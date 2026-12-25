import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Uso do sistema (0342): o PDV manda o resumo das telas pela outbox; nunca vira conflito nem soma duas vezes.

let a;
let b;
let platform;
let sequence = 0;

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

async function run(setup, sql, params) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const item = (payload) => {
  sequence += 1;
  return { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind: 'screen_usage', payload };
};
const push = async (terminal, sent) =>
  (await run((c) => setTerminal(c, terminal.id), 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([sent])]))[0].r.results[0].status;
const rowsOf = async (terminal) =>
  (await ownerPool.query(
    'SELECT app, screen, user_id, branch_id, opened_count, usage_day::text AS day FROM screen_usage WHERE terminal_id = $1 ORDER BY usage_day, app, screen', [terminal.id])).rows;
/** Meio-dia de Brasília de alguns dias atrás: longe da virada do dia. */
const at = (daysAgo, clock = '15:00:00') => `${new Date(Date.now() - daysAgo * 86_400_000).toISOString().slice(0, 10)}T${clock}Z`;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  platform = (await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma') RETURNING id", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(closePools);

describe('uso das telas do PDV', () => {
  it('soma no dia em que a tela foi aberta, com filial e terminal; repetido não soma de novo', async () => {
    const first = item({ items: [
      { app: 'pdv', screen: 'caixa', user_id: a.admin.id, count: 3, last: at(5) },
      // 2h em UTC ainda é o dia anterior em Brasília.
      { app: 'pdv', screen: 'caixa', user_id: a.admin.id, count: 1, last: at(4, '02:00:00.123456') },
      { app: 'display', screen: 'venda', user_id: null, count: 9, last: at(5) },
    ] });
    expect(await push(a.terminal1, first)).toBe('applied');
    await push(a.terminal1, first);
    expect(await push(a.terminal1, item({ items: [{ app: 'pdv', screen: 'caixa', user_id: a.admin.id, count: 2, last: at(5, '16:00:00') }] }))).toBe('applied');
    const day = at(5).slice(0, 10);
    expect(await rowsOf(a.terminal1)).toEqual([
      { app: 'display', screen: 'venda', user_id: null, branch_id: a.branch1.id, opened_count: 9, day },
      { app: 'pdv', screen: 'caixa', user_id: a.admin.id, branch_id: a.branch1.id, opened_count: 6, day },
    ]);

    const board = async (group) =>
      (await run((c) => setUser(c, platform.id), 'SELECT app.screen_usage_board($1::date, $1::date, $2) AS b', [day, group]))[0].b;
    const mine = await board(a.group.id);
    expect(mine.branches).toEqual([
      expect.objectContaining({ branch_id: a.branch1.id, app: 'display', opened: 9, people: 0, days: 1 }),
      expect.objectContaining({ branch_id: a.branch1.id, app: 'pdv', opened: 6, people: 1, days: 1 }),
    ]);
    expect(mine.clients.find((c) => c.group_id === a.group.id).apps).toEqual({ pdv: 6, display: 9 });
    // Sem cliente escolhido não há filiais.
    expect((await board(null)).branches).toEqual([]);
  });

  it('linha errada é ignorada sem conflito, e a certa do mesmo resumo entra', async () => {
    const good = { app: 'pdv', screen: 'entregas', user_id: null, count: 1, last: at(1) };
    const bad = [
      { ...good, screen: 'venda 123' }, { ...good, screen: null }, { ...good, screen: 'a'.repeat(101) }, { ...good, app: 'web' }, { ...good, count: 0 },
      { ...good, count: 'x' }, { ...good, last: 'ontem' }, { ...good, last: '2026-13-45T10:00:00Z' }, { ...good, last: at(90) },
      { ...good, last: at(-3) }, { ...good, user_id: 'eu' }, 'texto', null,
    ];
    expect(await push(a.terminal2, item({ items: [...bad, good] }))).toBe('applied');
    expect((await rowsOf(a.terminal2)).map((r) => [r.screen, r.opened_count])).toEqual([['entregas', 1]]);
    for (const payload of [{}, { items: 'x' }, { items: null }]) expect(await push(a.terminal2, item(payload))).toBe('applied');
  });

  it('pessoa de outro cliente não é gravada', async () => {
    await push(b.terminal1 ?? a.terminal2, item({ items: [{ app: 'pdv', screen: 'sangria', user_id: b.terminal1 ? a.admin.id : b.admin.id, count: 1, last: at(1) }] }));
    const { rows } = await ownerPool.query("SELECT user_id FROM screen_usage WHERE screen = 'sangria' AND economic_group_id = ANY ($1)", [[a.group.id, b.group.id]]);
    expect(rows).toEqual([{ user_id: null }]);
  });
});
