import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Suri Impressão no painel de Terminais: o caixa apresenta, a chave manda o sinal de vida.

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
beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

const asTerminal = async (terminal, sql, params) => {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await client.query("SELECT set_config('app.terminal_id', $1, true)", [terminal.id]);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
};
const introduce = (terminal, server, name = 'BALCAO') =>
  asTerminal(terminal, 'SELECT app.introduce_print_server($1, $2, $3, $4)', [server.id, server.hash, name, '0.1.4']);
const beat = async (hash, printers = ['Térmica do balcão']) =>
  (await appPool.query('SELECT app.record_print_server_heartbeat($1, $2, $3) AS ok', [hash, '0.1.5', printers])).rows[0].ok;
const newServer = () => ({ id: uuidV7(), hash: randomBytes(32) });
const listed = (userId, id) =>
  asUser(userId, async (client) => (await client.query('SELECT * FROM v_print_server WHERE id = $1', [id])).rows[0]);

describe('Suri Impressão na central', () => {
  it('o sinal conta o dia ligado uma vez por filial, à parte das telas abertas', async () => {
    const servers = [newServer(), newServer()];
    for (const server of servers) {
      await introduce(a.terminal2, server);
      await beat(server.hash);
      await beat(server.hash);
    }
    const { rows } = await ownerPool.query("SELECT screen, opened_count, user_id FROM screen_usage WHERE app = 'print' AND branch_id = $1", [a.branch2.id]);
    expect(rows).toEqual([{ screen: 'ligado', opened_count: 1, user_id: null }]);

    const { rows: [{ id }] } = await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma') RETURNING id", [a.group.id]);
    await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [id]);
    const board = async (app) => asUser(id, async (client) => (await client.query(
      "SELECT app.screen_usage_board((now() AT TIME ZONE 'America/Sao_Paulo')::date, (now() AT TIME ZONE 'America/Sao_Paulo')::date, NULL, $1) AS b", [app])).rows[0].b);
    const mine = (all) => all.clients.find((c) => c.group_id === a.group.id);
    expect(mine(await board(null))).toMatchObject({ opened: 0, days: 0, last_used_at: null, apps: {}, print_days: 1 });
    expect(mine(await board('print'))).toMatchObject({ opened: 1, days: 1, print_days: 1 });
  });

  it('apresentado pelo caixa, fica na filial dele; o sinal de vida deixa online; 3 minutos sem sinal, offline', async () => {
    const server = newServer();
    expect(await beat(server.hash)).toBe(false);
    await introduce(a.terminal1, server);
    expect(await listed(a.admin.id, server.id)).toMatchObject({
      branch_id: a.branch1.id, name: 'BALCAO', app_version: '0.1.4', printers: [], last_seen_at: null, connectivity: 'offline',
    });
    expect(await beat(server.hash)).toBe(true);
    expect(await listed(a.admin.id, server.id)).toMatchObject({ app_version: '0.1.5', printers: ['Térmica do balcão'], connectivity: 'online' });
    await ownerPool.query("UPDATE print_server SET last_seen_at = now() - interval '4 minutes' WHERE id = $1", [server.id]);
    expect((await listed(a.admin.id, server.id)).connectivity).toBe('offline');
  });

  it('outro grupo não vê nem toma a identidade; outra chave também não', async () => {
    const server = newServer();
    await introduce(a.terminal1, server);
    expect(await listed(b.admin.id, server.id)).toBeUndefined();
    await expect(introduce(b.terminal1, server)).rejects.toSatisfy(hasCode('FA417'));
    await expect(introduce(a.terminal1, { ...server, hash: randomBytes(32) })).rejects.toSatisfy(hasCode('FA417'));
    // Outro caixa da rede atualiza o nome, mas não muda a filial.
    await introduce(a.terminal2, server, 'ESCRITORIO');
    expect(await listed(a.admin.id, server.id)).toMatchObject({ name: 'ESCRITORIO', branch_id: a.branch1.id });
  });

  it('removido some e a chave deixa de valer; volta se um caixa ainda o usa', async () => {
    const server = newServer();
    await introduce(a.terminal1, server);
    const remove = (userId) => asUser(userId, (client) => client.query('SELECT app.remove_print_server($1)', [server.id]));
    await expect(remove(b.admin.id)).rejects.toSatisfy(hasCode('FA006'));
    await ownerPool.query('UPDATE print_server SET deleted_at = now() WHERE id = $1', [server.id]);
    expect(await listed(a.admin.id, server.id)).toBeUndefined();
    expect(await beat(server.hash)).toBe(false);
    await expect(remove(a.admin.id)).rejects.toSatisfy(hasCode('FA006'));
    await introduce(a.terminal2, server);
    expect((await listed(a.admin.id, server.id)).branch_id).toBe(a.branch2.id);
    expect(await beat(server.hash)).toBe(true);
    await remove(a.admin.id);
  });

  it('o aplicativo não lê o resumo da chave; sem terminal ativo não apresenta', async () => {
    await expect(asUser(a.admin.id, (client) => client.query('SELECT token_hash FROM print_server'))).rejects.toThrow(/permission denied/);
    const server = newServer();
    await expect(appPool.query('SELECT app.introduce_print_server($1, $2, $3, $4)', [server.id, server.hash, 'X', '1'])).rejects.toSatisfy(hasCode('FA306'));
  });
});
