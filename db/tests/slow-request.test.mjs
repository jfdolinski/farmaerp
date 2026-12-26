import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Consultas lentas (0346): um contador por dia, cliente e rota; o administrador da plataforma lê só números.

let a;
let b;
let platform;

async function asUser(user, sql, params = [], terminal = null) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    if (user) await setUser(client, user.id);
    if (terminal) await client.query("SELECT set_config('app.terminal_id', $1, true)", [terminal.id]);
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
const slow = (user, route, ms, method = 'GET', terminal = null) =>
  asUser(user, 'SELECT app.record_slow_request($1, $2, $3)', [method, route, ms], terminal);
const rowsOf = async (group) =>
  (await ownerPool.query('SELECT method, route, request_count, total_ms::int, max_ms FROM slow_request WHERE economic_group_id = $1 ORDER BY route, method', [group.id])).rows;
const today = () => new Date().toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
const board = async (from, to, group = null, user = platform) =>
  (await asUser(user, 'SELECT app.slow_request_board($1, $2, $3) AS b', [from, to, group]))[0].b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows } = await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma lenta') RETURNING id", [a.group.id]);
  platform = rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(closePools);

describe('contagem', () => {
  it('soma na mesma linha do dia: quantidade, tempo total e o pior tempo', async () => {
    await slow(a.admin, '/admin/purchase-invoices/:id/prices', 1500);
    await slow(a.admin, '/admin/purchase-invoices/:id/prices', 4000);
    await slow(a.oneBranchUser, '/admin/purchase-invoices/:id/prices', 1200);
    await slow(a.admin, '/admin/purchase-invoices/:id/prices', 2000, 'POST');
    expect(await rowsOf(a.group)).toEqual([
      { method: 'GET', route: '/admin/purchase-invoices/:id/prices', request_count: 3, total_ms: 6700, max_ms: 4000 },
      { method: 'POST', route: '/admin/purchase-invoices/:id/prices', request_count: 1, total_ms: 2000, max_ms: 2000 },
    ]);
  });

  it('o terminal conta para o cliente dele; sem cliente identificado, não grava', async () => {
    await slow(null, '/sync/outbox', 3000, 'POST', b.terminal1);
    expect(await rowsOf(b.group)).toEqual([{ method: 'POST', route: '/sync/outbox', request_count: 1, total_ms: 3000, max_ms: 3000 }]);
    const before = (await ownerPool.query('SELECT count(*)::int AS n FROM slow_request')).rows[0].n;
    await slow(null, '/health', 3000);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM slow_request')).rows[0].n).toBe(before);
  });

  it('só o modelo da rota entra: endereço com identificador, número ou parâmetros é recusado', async () => {
    for (const route of [
      '/admin/purchase-invoices/019a0000-0000-7000-8000-000000000027/prices',
      '/admin/customers/12345',
      '/admin/customers?q=MARIA',
      '/admin/customers/maria silva',
      'admin/customers',
      '',
    ]) {
      await expect(slow(a.admin, route, 1500), route).rejects.toSatisfy(hasCode('FA435'));
    }
    await expect(slow(a.admin, '/admin/customers', 1500, 'TRACE')).rejects.toSatisfy(hasCode('FA435'));
    await expect(slow(a.admin, '/admin/customers', 0)).rejects.toSatisfy(hasCode('FA005'));
    await expect(slow(a.admin, null, 1500)).rejects.toSatisfy(hasCode('FA005'));
    // Rota com ponto e parâmetro, como está no código.
    await slow(a.admin, '/sales/:id/nfce.xml', 1100);
  });

  it('tempo absurdo fica no teto de 2 minutos', async () => {
    await slow(a.admin, '/admin/dashboard', 9_000_000);
    expect((await rowsOf(a.group)).find((row) => row.route === '/admin/dashboard')).toMatchObject({ total_ms: 120000, max_ms: 120000 });
  });

  it('a aplicação não lê nem altera a tabela direto', async () => {
    expect(await asUser(a.admin, 'SELECT count(*)::int AS n FROM slow_request')).toEqual([{ n: 0 }]);
    await expect(asUser(a.admin, "UPDATE slow_request SET request_count = 99")).rejects.toThrow(/permission denied/);
    await expect(ownerPool.query('DELETE FROM slow_request')).rejects.toSatisfy(hasCode('FA103'));
  });
});

describe('painel da plataforma', () => {
  it('só o administrador da plataforma; período inválido é recusado', async () => {
    await expect(board(today(), today(), null, a.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(board('2026-02-01', '2026-01-01')).rejects.toSatisfy(hasCode('FA005'));
    await expect(board('2024-01-01', '2026-01-01')).rejects.toSatisfy(hasCode('FA005'));
  });

  it('rotas com as que mais custaram primeiro, e os clientes; o filtro de cliente vale para as rotas', async () => {
    const all = await board(today(), today());
    const prices = all.routes.find((row) => row.route === '/admin/purchase-invoices/:id/prices' && row.method === 'GET');
    expect(prices).toMatchObject({ requests: 3, average_ms: 2233, max_ms: 4000, total_ms: 6700, days: 1 });
    expect(prices.clients).toBeGreaterThanOrEqual(1);
    const totals = all.routes.map((row) => row.total_ms);
    expect(totals).toEqual([...totals].sort((x, y) => y - x));
    expect(all.clients.find((row) => row.group_id === b.group.id)).toMatchObject({ name: b.group.name, requests: 1, routes: 1, max_ms: 3000 });
    const onlyB = await board(today(), today(), b.group.id);
    expect(onlyB.routes).toEqual([expect.objectContaining({ method: 'POST', route: '/sync/outbox', requests: 1, clients: 1 })]);
    expect(onlyB.clients.length).toBe(all.clients.length);
    // Nada de quem chamou: só números.
    expect(JSON.stringify(all)).not.toContain(a.admin.id);
  });

  it('fora do período não entra', async () => {
    await ownerPool.query(
      `INSERT INTO slow_request (economic_group_id, slow_day, method, route, request_count, total_ms, max_ms, last_at)
       VALUES ($1, '2026-01-10', 'GET', '/admin/old', 5, 9000, 3000, '2026-01-10T15:00:00Z')`, [a.group.id]);
    expect((await board(today(), today())).routes.some((row) => row.route === '/admin/old')).toBe(false);
    expect((await board('2026-01-01', '2026-01-31')).routes).toEqual([expect.objectContaining({ route: '/admin/old', requests: 5, average_ms: 1800 })]);
  });
});
