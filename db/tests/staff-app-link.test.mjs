import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Vínculo do Suri Equipe por código: a pessoa gera o código na retaguarda e o celular o troca por
// uma sessão. Uso único, 5 minutos, um por vez, e só o resumo do código fica guardado.

let a;
const hash = () => createHash('sha256').update(randomBytes(32)).digest('hex');

async function run(setup, sql, params = []) {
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
const as = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
// Sem usuário na sessão, como o app antes de entrar.
const anonymous = (sql, params) => run(async () => {}, sql, params);
const create = (user, code) => as(user, 'SELECT app.create_staff_app_link($1, $2) AS r', [code, '10.1.2.3']).then((rows) => rows[0].r);
const redeem = (code, token = hash()) =>
  anonymous('SELECT app.redeem_staff_app_link($1, $2, $3) AS r', [code, token, '10.9.8.7']).then((rows) => rows[0].r);

beforeAll(async () => {
  ({ a } = await createFixtures());
  for (const user of [a.admin, a.oneBranchUser]) {
    await ownerPool.query(
      `INSERT INTO user_credential (user_id, password_hash, must_change_password)
       SELECT $1, 'resumo-de-teste', false WHERE NOT EXISTS (SELECT 1 FROM user_credential WHERE user_id = $1 AND deleted_at IS NULL)`,
      [user.id],
    );
  }
});

afterAll(closePools);

describe('vínculo do app do funcionário por código', () => {
  it('o código vira uma sessão da pessoa, uma vez só', async () => {
    const code = hash();
    const token = hash();
    const created = await create(a.admin, code);
    expect(new Date(created.expiresAt).getTime()).toBeGreaterThan(Date.now() + 4 * 60_000);
    expect(new Date(created.expiresAt).getTime()).toBeLessThan(Date.now() + 6 * 60_000);

    expect(await redeem(code, token)).toEqual({ mustChangePassword: false });
    const session = await ownerPool.query('SELECT user_id, revoked_at FROM user_session WHERE token_hash = $1', [token]);
    // A sessão do vínculo é a do celular (30 dias sem uso).
    expect((await ownerPool.query('SELECT long_lived FROM user_session WHERE token_hash = $1', [token])).rows[0].long_lived).toBe(true);
    expect(session.rows).toEqual([{ user_id: a.admin.id, revoked_at: null }]);
    const events = await ownerPool.query(
      `SELECT event_type, host(ip_address) AS ip FROM auth_event WHERE user_id = $1 AND event_type LIKE 'app_link%' ORDER BY created_at DESC LIMIT 2`,
      [a.admin.id],
    );
    expect(events.rows).toEqual([{ event_type: 'app_link_login', ip: '10.9.8.7' }, { event_type: 'app_link_created', ip: '10.1.2.3' }]);

    // Usado: não vale de novo.
    await expect(redeem(code)).rejects.toSatisfy(hasCode('FA561'));
  });

  it('código desconhecido, vencido ou cancelado por um novo dão o mesmo erro', async () => {
    await expect(redeem(hash())).rejects.toSatisfy(hasCode('FA561'));

    const expired = hash();
    await create(a.admin, expired);
    await ownerPool.query('ALTER TABLE staff_app_link DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query(`UPDATE staff_app_link SET expires_at = now() - interval '1 second' WHERE code_hash = $1`, [expired]);
    } finally {
      await ownerPool.query('ALTER TABLE staff_app_link ENABLE TRIGGER block_immutable_columns');
    }
    await expect(redeem(expired)).rejects.toSatisfy(hasCode('FA561'));

    // Um código por vez: o segundo cancela o primeiro, e o de outra pessoa não é afetado.
    const first = hash();
    const second = hash();
    const other = hash();
    await create(a.oneBranchUser, other);
    await create(a.admin, first);
    await create(a.admin, second);
    await expect(redeem(first)).rejects.toSatisfy(hasCode('FA561'));
    expect(await redeem(second)).toEqual({ mustChangePassword: false });
    expect(await redeem(other)).toEqual({ mustChangePassword: false });
  });

  it('pessoa inativa ou com a conta bloqueada não entra pelo código', async () => {
    const inactive = hash();
    await create(a.oneBranchUser, inactive);
    await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [a.oneBranchUser.id]);
    try {
      await expect(redeem(inactive)).rejects.toSatisfy(hasCode('FA561'));
    } finally {
      await ownerPool.query('UPDATE user_account SET is_active = true WHERE id = $1', [a.oneBranchUser.id]);
    }

    const locked = hash();
    await create(a.admin, locked);
    await ownerPool.query(`UPDATE user_credential SET locked_until = now() + interval '10 minutes' WHERE user_id = $1`, [a.admin.id]);
    try {
      await expect(redeem(locked)).rejects.toSatisfy(hasCode('FA561'));
    } finally {
      await ownerPool.query('UPDATE user_credential SET locked_until = NULL WHERE user_id = $1', [a.admin.id]);
    }
    expect(await redeem(locked)).toEqual({ mustChangePassword: false });
  });

  it('sem sessão não gera código; o resumo é conferido e não sai pela view', async () => {
    await expect(anonymous('SELECT app.create_staff_app_link($1, $2)', [hash(), ''])).rejects.toSatisfy(hasCode('FA006'));
    await expect(create(a.admin, 'abc')).rejects.toSatisfy(hasCode('FA005'));
    await create(a.admin, hash());
    const mine = await as(a.admin, 'SELECT * FROM v_staff_app_link ORDER BY created_at DESC LIMIT 1');
    expect(mine[0]).toMatchObject({ user_id: a.admin.id, used_at: null, cancelled_at: null });
    expect(mine[0].code_hash).toBeUndefined();
    await expect(as(a.admin, 'SELECT code_hash FROM staff_app_link')).rejects.toMatchObject({ code: '42501' });
    // Cada pessoa vê só os próprios vínculos.
    expect(await as(a.oneBranchUser, 'SELECT 1 FROM v_staff_app_link WHERE user_id = $1', [a.admin.id])).toEqual([]);
  });
});
