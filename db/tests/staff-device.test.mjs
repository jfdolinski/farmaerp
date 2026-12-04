import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Aparelho autorizado a liberar pelo app: a pessoa autoriza o próprio celular, a chave confere só
// para ela e a autorização cai ao remover o aparelho ou quando a senha muda.

let a;
let b;
const key = () => createHash('sha256').update(randomBytes(32)).digest('hex');
const newId = async () => (await ownerPool.query('SELECT uuidv7() AS id')).rows[0].id;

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
const register = (user, id, hash, name = 'Moto G de teste') =>
  as(user, 'SELECT app.register_staff_device($1, $2, $3) AS r', [id, name, hash]).then((rows) => rows[0].r);
const confirm = (user, id, hash) => as(user, 'SELECT app.confirm_staff_device($1, $2)', [id, hash]);
const revoke = (user, id) => as(user, 'SELECT app.revoke_staff_device($1)', [id]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});

afterAll(closePools);

describe('aparelho autorizado a liberar', () => {
  it('autoriza, confere a chave e marca o uso; repetir o envio não duplica', async () => {
    const id = await newId();
    const hash = key();
    expect(await register(a.admin, id, hash, '  Moto G de teste ')).toEqual({ id, name: 'Moto G de teste' });
    expect(await register(a.admin, id, hash)).toMatchObject({ id });
    const count = await ownerPool.query('SELECT count(*)::int AS n FROM staff_device WHERE id = $1', [id]);
    expect(count.rows[0].n).toBe(1);

    await confirm(a.admin, id, hash);
    const mine = await as(a.admin, 'SELECT * FROM v_staff_device WHERE id = $1', [id]);
    expect(mine[0]).toMatchObject({ name: 'Moto G de teste', revoked_at: null });
    expect(mine[0].last_used_at).not.toBeNull();
    // O resumo da chave não sai pela view nem pela tabela.
    expect(mine[0].key_hash).toBeUndefined();
    await expect(as(a.admin, 'SELECT key_hash FROM staff_device')).rejects.toMatchObject({ code: '42501' });
  });

  it('chave errada, aparelho de outra pessoa ou desconhecido dão o mesmo erro', async () => {
    const id = await newId();
    const hash = key();
    await register(a.admin, id, hash);
    await expect(confirm(a.admin, id, key())).rejects.toSatisfy(hasCode('FA544'));
    await expect(confirm(b.admin, id, hash)).rejects.toSatisfy(hasCode('FA544'));
    await expect(confirm(a.admin, await newId(), hash)).rejects.toSatisfy(hasCode('FA544'));
    // Outra pessoa não enxerga nem remove o aparelho.
    expect(await as(b.admin, 'SELECT id FROM v_staff_device WHERE id = $1', [id])).toEqual([]);
    await expect(revoke(b.admin, id)).rejects.toSatisfy(hasCode('FA006'));
    // Nem reaproveita o id com outra chave.
    await expect(register(b.admin, id, key())).rejects.toSatisfy(hasCode('FA005'));
    await confirm(a.admin, id, hash);
  });

  it('removido, o aparelho deixa de valer; remover de novo não dá erro', async () => {
    const id = await newId();
    const hash = key();
    await register(a.admin, id, hash);
    await revoke(a.admin, id);
    await revoke(a.admin, id);
    await expect(confirm(a.admin, id, hash)).rejects.toSatisfy(hasCode('FA544'));
    await expect(register(a.admin, id, hash)).rejects.toSatisfy(hasCode('FA005'));
  });

  it('senha nova derruba os aparelhos da pessoa, e só os dela', async () => {
    const mine = await newId();
    const other = await newId();
    const hash = key();
    await register(a.admin, mine, hash);
    await register(b.admin, other, hash);
    for (const user of [a.admin, b.admin]) {
      await ownerPool.query(
        `INSERT INTO user_credential (user_id, password_hash) SELECT $1, 'hash-de-teste'
          WHERE NOT EXISTS (SELECT 1 FROM user_credential WHERE user_id = $1 AND deleted_at IS NULL)`,
        [user.id],
      );
    }
    // Mudança que não mexe na senha (tentativa errada) não derruba.
    await ownerPool.query('UPDATE user_credential SET failed_attempts = failed_attempts + 1 WHERE user_id = $1', [a.admin.id]);
    await confirm(a.admin, mine, hash);
    await ownerPool.query("UPDATE user_credential SET password_hash = 'outro-hash-de-teste' WHERE user_id = $1", [a.admin.id]);
    await expect(confirm(a.admin, mine, hash)).rejects.toSatisfy(hasCode('FA544'));
    await confirm(b.admin, other, hash);
  });

  it('dados inválidos são recusados, e o aparelho não é apagado nem alterado', async () => {
    await expect(register(a.admin, await newId(), key(), '  ')).rejects.toSatisfy(hasCode('FA005'));
    await expect(register(a.admin, await newId(), key(), 'x'.repeat(81))).rejects.toSatisfy(hasCode('FA005'));
    await expect(register(a.admin, await newId(), 'abc')).rejects.toSatisfy(hasCode('FA005'));
    await expect(register(a.admin, null, key())).rejects.toSatisfy(hasCode('FA005'));
    const id = await newId();
    await register(a.admin, id, key());
    await expect(ownerPool.query('DELETE FROM staff_device WHERE id = $1', [id])).rejects.toThrow();
    await expect(ownerPool.query("UPDATE staff_device SET name = 'Outro' WHERE id = $1", [id])).rejects.toThrow();
    await expect(as(a.admin, "UPDATE staff_device SET revoked_at = now() WHERE id = $1", [id])).rejects.toMatchObject({ code: '42501' });
  });
});
