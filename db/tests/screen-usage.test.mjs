import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Uso do sistema (0341): um contador por dia, tela e pessoa; o administrador da plataforma lê só números.

let a;
let b;
let platform;

async function asUser(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const open = (user, screen, tab = '', app = 'web') => asUser(user, 'SELECT app.record_screen_usage($1, $2, $3)', [app, screen, tab]);
const rowsOf = async (user) =>
  (await ownerPool.query('SELECT app, screen, tab, opened_count FROM screen_usage WHERE user_id = $1 ORDER BY app, screen, tab', [user.id])).rows;
/** Aberturas já contadas de dias passados, gravadas direto. */
const past = (group, user, day, screen, opened, tab = '') =>
  ownerPool.query(
    `INSERT INTO screen_usage (economic_group_id, usage_day, app, screen, tab, user_id, opened_count, last_opened_at)
     VALUES ($1, $2::date, 'web', $3, $4, $5, $6, ($2::date + time '12:00') AT TIME ZONE 'America/Sao_Paulo')`,
    [group.id, day, screen, tab, user.id, opened]);
const board = async (from, to, group = null, app = null, user = platform) =>
  (await asUser(user, 'SELECT app.screen_usage_board($1, $2, $3, $4) AS b', [from, to, group, app]))[0].b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows } = await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma') RETURNING id", [a.group.id]);
  platform = rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(closePools);

describe('contagem', () => {
  it('soma na mesma linha do dia; a aba conta à parte', async () => {
    await open(a.admin, '/vendas');
    await open(a.admin, '/vendas');
    await open(a.admin, '/vendas/[id]');
    await open(a.admin, '/vendas/[id]', 'itens');
    await open(a.admin, '/');
    await open(a.admin, 'venda', '', 'staff');
    expect(await rowsOf(a.admin)).toEqual([
      { app: 'staff', screen: 'venda', tab: '', opened_count: 1 },
      { app: 'web', screen: '/', tab: '', opened_count: 1 },
      { app: 'web', screen: '/vendas', tab: '', opened_count: 2 },
      { app: 'web', screen: '/vendas/[id]', tab: '', opened_count: 1 },
      { app: 'web', screen: '/vendas/[id]', tab: 'itens', opened_count: 1 },
    ].sort((x, y) => x.app.localeCompare(y.app) || x.screen.localeCompare(y.screen) || x.tab.localeCompare(y.tab)));
  });

  it('duas ao mesmo tempo não se perdem nem duplicam', async () => {
    await Promise.all(Array.from({ length: 6 }, () => open(b.admin, '/estoque')));
    expect(await rowsOf(b.admin)).toEqual([{ app: 'web', screen: '/estoque', tab: '', opened_count: 6 }]);
  });

  it('registro, número, busca ou texto livre não entram', async () => {
    for (const screen of ['/vendas/019a0000-0000-7000-8000-000000000001', '/vendas/123', '/clientes?busca=maria', '/Vendas', 'João da Silva', '', '/vendas/']) {
      await expect(open(a.admin, screen), screen).rejects.toMatchObject({ constraint: 'screen_usage_screen_check' });
    }
    await expect(open(a.admin, '/vendas', '019a0000')).rejects.toMatchObject({ constraint: 'screen_usage_tab_check' });
    await expect(open(a.admin, '/vendas', '', 'pdv')).rejects.toSatisfy(hasCode('FA005'));
  });

  it('a aplicação não lê nem grava a tabela direto', async () => {
    expect(await asUser(a.admin, 'SELECT * FROM v_screen_usage')).toEqual([]);
    await expect(asUser(a.admin, "UPDATE screen_usage SET opened_count = 99")).rejects.toMatchObject({ code: '42501' });
  });
});

describe('Plataforma › Uso do sistema', () => {
  it('por cliente e por tela, com o período anterior e sem dizer quem usou', async () => {
    await past(a.group, a.admin, '2025-03-05', '/vendas', 4);
    await past(a.group, a.admin, '2025-03-06', '/vendas', 6);
    await past(a.group, a.admin, '2025-03-06', '/vendas', 50, 'itens');
    await past(a.group, platform, '2025-03-06', '/estoque', 3);
    await past(b.group, b.admin, '2025-03-10', '/vendas', 7);
    // Dez dias antes: o período de comparação.
    await past(a.group, a.admin, '2025-02-25', '/vendas', 20);
    await past(a.group, a.admin, '2025-02-18', '/vendas', 999);

    const all = await board('2025-03-01', '2025-03-10');
    expect(all).toMatchObject({ previous_from: '2025-02-19', previous_to: '2025-02-28' });
    const client = (group) => all.clients.find((row) => row.group_id === group.id);
    // A aba não soma nas aberturas da tela.
    expect(client(a.group)).toMatchObject({ days: 2, people: 2, opened: 13, previous_opened: 20, apps: { web: 13 } });
    expect(client(b.group)).toMatchObject({ days: 1, people: 1, opened: 7, previous_opened: 0 });
    expect(all.screens).toContainEqual(expect.objectContaining({ screen: '/vendas', tab: '', opened: 17, clients: 2, people: 2 }));
    expect(all.screens).toContainEqual(expect.objectContaining({ screen: '/vendas', tab: 'itens', opened: 50, clients: 1 }));
    expect(all.days).toEqual([
      { day: '2025-03-05', opened: 4, people: 1 }, { day: '2025-03-06', opened: 9, people: 2 }, { day: '2025-03-10', opened: 7, people: 1 }]);
    for (const user of [a.admin, platform, b.admin]) expect(JSON.stringify(all)).not.toContain(user.id);

    const one = await board('2025-03-01', '2025-03-10', b.group.id);
    expect(one.screens).toHaveLength(1);
    expect(one.days).toEqual([{ day: '2025-03-10', opened: 7, people: 1 }]);
    expect((await board('2025-03-01', '2025-03-10', null, 'staff')).screens).toEqual([]);
  });

  it('cliente sem uso no período aparece com zero e com a última vez', async () => {
    const { clients } = await board('2020-01-01', '2020-01-31');
    const row = clients.find((c) => c.group_id === b.group.id);
    expect(row).toMatchObject({ opened: 0, people: 0, days: 0, apps: {} });
    expect(row.last_used_at).toEqual(expect.any(String));
  });

  it('só o administrador da plataforma; período inválido é recusado', async () => {
    await expect(board('2025-03-01', '2025-03-10', null, null, a.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(board('2025-03-10', '2025-03-01')).rejects.toSatisfy(hasCode('FA005'));
    await expect(board('2023-01-01', '2025-03-01')).rejects.toSatisfy(hasCode('FA005'));
    await expect(board('2025-03-01', '2025-03-10', null, 'outro')).rejects.toSatisfy(hasCode('FA005'));
  });
});
