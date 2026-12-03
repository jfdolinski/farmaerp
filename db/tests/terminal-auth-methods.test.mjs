import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Formas de entrar por terminal: só PIN até alguém escolher; a digital espera o leitor.

let a;
let b;
let manager;
beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows: [user] } = await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Gerente Fictício'],
  );
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [user.id, a.managerRole.id]);
  manager = user;
});
afterAll(closePools);

const set = (client, terminal, methods) => client.query('SELECT app.set_terminal_auth_methods($1, $2)', [terminal, methods]);
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const methodsOf = async (client, terminal) =>
  (await client.query('SELECT auth_methods FROM v_terminal_monitor WHERE id = $1', [terminal])).rows[0].auth_methods;

describe('formas de entrar do terminal', () => {
  it('começa só com PIN; quem aprova terminais muda, sem repetir e na mesma ordem', async () => {
    await asUser(a.admin.id, async (client) => {
      expect(await methodsOf(client, a.terminal1.id)).toEqual(['pin']);
      await set(client, a.terminal1.id, ['face', 'pin', 'face']);
      expect(await methodsOf(client, a.terminal1.id)).toEqual(['pin', 'face']);
      await set(client, a.terminal1.id, ['face']);
      expect(await methodsOf(client, a.terminal1.id)).toEqual(['face']);
    });
  });

  it('vazia, digital, desconhecida ou nula é recusada', async () => {
    await asUser(a.admin.id, async (client) => {
      for (const bad of [[], ['fingerprint'], ['pin', 'fingerprint'], ['senha'], null]) {
        await expectCode(client, () => set(client, a.terminal1.id, bad), 'FA513');
      }
      expect(await methodsOf(client, a.terminal1.id)).toEqual(['pin']);
    });
  });

  it('o gerente e outro grupo não mudam', async () => {
    await asUser(manager.id, (client) => expectCode(client, () => set(client, a.terminal1.id, ['face']), 'FA002'));
    await asUser(b.admin.id, async (client) => {
      await client.query('SAVEPOINT s');
      await expect(set(client, a.terminal1.id, ['face'])).rejects.toThrow();
      await client.query('ROLLBACK TO s');
    });
  });

  it('desce ao PDV com os dados fiscais, cada terminal com a sua', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const data = async (terminal) =>
        (await client.query('SELECT app.pdv_fiscal_data($1, $2) AS d', [a.branch1.id, terminal])).rows[0].d.auth_methods;
      const mark = async () =>
        (await client.query("SELECT max(xid::text::bigint) AS x FROM sync_change WHERE entity = 'fiscal' AND entity_id = $1", [a.branch1.id])).rows[0].x;
      expect(await data(a.terminal1.id)).toEqual(['pin']);
      const before = await mark();
      await client.query("UPDATE terminal SET auth_methods = '{face}' WHERE id = $1", [a.terminal1.id]);
      expect(BigInt(await mark())).toBeGreaterThan(BigInt(before ?? 0));
      expect(await data(a.terminal1.id)).toEqual(['face']);
      await expect(client.query("UPDATE terminal SET auth_methods = '{}' WHERE id = $1", [a.terminal1.id])).rejects.toMatchObject({ code: '23514' });
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
