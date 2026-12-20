import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, closePools, createFixtures } from './helpers.mjs';

// Segurança: a regra do PIN de um usuário não pode ser lida por quem é de outro grupo econômico.
// app.user_pin_policy(uuid) ficou só para as funções do banco; a retaguarda usa a versão checada.

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('regra do PIN por grupo', () => {
  it('o administrador lê a regra de um usuário do próprio grupo', async () => {
    await asUser(a.admin.id, async (client) => {
      const { rows } = await client.query('SELECT * FROM app.user_pin_policy_checked($1)', [a.twoBranchesUser.id]);
      expect(rows).toEqual([{ complexity: 'simple', max_age_days: null }]);
    });
  });

  it('o administrador de outro grupo não lê a regra, nem de um usuário que não existe', async () => {
    await asUser(b.admin.id, async (client) => {
      const other = await client.query('SELECT * FROM app.user_pin_policy_checked($1)', [a.twoBranchesUser.id]);
      expect(other.rows).toEqual([{ complexity: null, max_age_days: null }]);
      const missing = await client.query('SELECT * FROM app.user_pin_policy_checked($1)', ['01a29164-fc88-7441-a3d6-ad70cbb5c8ab']);
      expect(missing.rows).toEqual([{ complexity: null, max_age_days: null }]);
    });
  });

  it('o papel da API não executa a função sem checagem', async () => {
    await asUser(b.admin.id, async (client) => {
      await client.query('SAVEPOINT s');
      await expect(client.query('SELECT * FROM app.user_pin_policy($1)', [a.twoBranchesUser.id])).rejects.toMatchObject({ code: '42501' });
      await client.query('ROLLBACK TO s');
    });
  });
});
