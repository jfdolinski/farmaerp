import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Telas favoritas da retaguarda, por usuário.
let a;
let b;

async function as(user, sql, params = []) {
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
const mark = (user, href, on = true) => as(user, 'SELECT app.set_favorite_screen($1, $2) AS r', [href, on]).then((r) => r[0].r);
const mine = (user) => as(user, 'SELECT app.my_favorite_screens() AS r').then((r) => r[0].r);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('telas favoritas', () => {
  it('marca na ordem, não repete, desmarca; cada usuário vê só as suas', async () => {
    expect(await mine(a.admin)).toEqual([]);
    await mark(a.admin, '/produtos');
    await mark(a.admin, '/notas/entrada');
    expect(await mark(a.admin, '/produtos')).toEqual(['/produtos', '/notas/entrada']);
    expect(await mark(a.admin, '/produtos', false)).toEqual(['/notas/entrada']);
    expect(await mark(a.admin, '/produtos')).toEqual(['/notas/entrada', '/produtos']);
    expect(await mine(a.oneBranchUser)).toEqual([]);
    expect(await mine(b.admin)).toEqual([]);
    // A tabela só mostra as do próprio usuário.
    expect(await as(a.oneBranchUser, 'SELECT href FROM v_user_favorite_screen')).toEqual([]);
    expect((await as(a.admin, 'SELECT href FROM v_user_favorite_screen ORDER BY created_at')).map((r) => r.href)).toEqual(['/notas/entrada', '/produtos']);
    const removed = (await ownerPool.query('SELECT count(*)::int AS n FROM user_favorite_screen WHERE user_id = $1 AND deleted_at IS NOT NULL', [a.admin.id])).rows[0].n;
    expect(removed).toBe(1);
  });

  it('recusa caminho inválido e mais de 30', async () => {
    // O Painel (/) também pode.
    expect(await mark(b.admin, '/')).toEqual(['/']);
    for (const bad of ['produtos', '/Produtos', '/a/b/c/d/e', 'https://x.test', '/a?b=1', '//', '/a/', null]) {
      await expect(mark(a.oneBranchUser, bad)).rejects.toSatisfy(hasCode('FA299'));
    }
    for (let i = 0; i < 30; i += 1) await mark(a.oneBranchUser, `/tela-${i}`);
    await expect(mark(a.oneBranchUser, '/tela-30')).rejects.toSatisfy(hasCode('FA299'));
    // Repetir uma que já está não conta como nova.
    expect(await mark(a.oneBranchUser, '/tela-0')).toHaveLength(30);
  });
});
