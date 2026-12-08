import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Atalho do PDV para a retaguarda: o terminal pede o código de quem está no caixa e o navegador o
// troca por uma sessão. Uso único, 1 minuto, um por vez, e só o resumo do código fica guardado.

let a;
let b;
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
const asTerminal = (terminal, sql, params) => run((c) => setTerminal(c, terminal?.id), sql, params);
const as = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
// Sem usuário na sessão, como o navegador antes de entrar.
const anonymous = (sql, params) => run(async () => {}, sql, params);
const create = (terminal, user, code = hash()) =>
  asTerminal(terminal, 'SELECT app.create_web_access_link($1, $2, $3) AS r', [user.id, code, '10.1.2.3']).then((rows) => rows[0].r);
const redeem = (code, token = hash()) =>
  anonymous('SELECT app.redeem_web_access_link($1, $2, $3) AS r', [code, token, '10.9.8.7']).then((rows) => rows[0].r);
const credential = (user) =>
  ownerPool.query(
    `INSERT INTO user_credential (user_id, password_hash, must_change_password)
     SELECT $1, 'resumo-de-teste', false WHERE NOT EXISTS (SELECT 1 FROM user_credential WHERE user_id = $1 AND deleted_at IS NULL)`,
    [user.id],
  );

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  for (const user of [a.admin, a.oneBranchUser, b.admin]) await credential(user);
});

afterAll(closePools);

describe('acesso à retaguarda pelo PDV', () => {
  it('o código do terminal vira uma sessão comum da pessoa, uma vez só', async () => {
    const code = hash();
    const token = hash();
    const created = await create(a.terminal1, a.oneBranchUser, code);
    expect(new Date(created.expiresAt).getTime()).toBeGreaterThan(Date.now() + 30_000);
    expect(new Date(created.expiresAt).getTime()).toBeLessThan(Date.now() + 90_000);

    expect(await redeem(code, token)).toEqual({ mustChangePassword: false });
    const session = await ownerPool.query('SELECT user_id, revoked_at, long_lived FROM user_session WHERE token_hash = $1', [token]);
    expect(session.rows).toEqual([{ user_id: a.oneBranchUser.id, revoked_at: null, long_lived: false }]);
    const events = await ownerPool.query(
      `SELECT event_type, host(ip_address) AS ip FROM auth_event WHERE user_id = $1 AND event_type LIKE 'web_link%' ORDER BY created_at DESC LIMIT 2`,
      [a.oneBranchUser.id],
    );
    expect(events.rows).toEqual([{ event_type: 'web_link_login', ip: '10.9.8.7' }, { event_type: 'web_link_created', ip: '10.1.2.3' }]);
    const link = await ownerPool.query('SELECT terminal_id, used_at IS NOT NULL AS used FROM web_access_link WHERE code_hash = $1', [code]);
    expect(link.rows).toEqual([{ terminal_id: a.terminal1.id, used: true }]);

    // Usado: não vale de novo.
    await expect(redeem(code)).rejects.toSatisfy(hasCode('FA261'));
  });

  it('código desconhecido, vencido ou cancelado por um novo dão o mesmo erro', async () => {
    await expect(redeem(hash())).rejects.toSatisfy(hasCode('FA261'));

    const expired = hash();
    await create(a.terminal1, a.admin, expired);
    await ownerPool.query('ALTER TABLE web_access_link DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query(`UPDATE web_access_link SET expires_at = now() - interval '1 second' WHERE code_hash = $1`, [expired]);
    } finally {
      await ownerPool.query('ALTER TABLE web_access_link ENABLE TRIGGER block_immutable_columns');
    }
    await expect(redeem(expired)).rejects.toSatisfy(hasCode('FA261'));

    // Um código por vez: o segundo cancela o primeiro, e o de outra pessoa não é afetado.
    const first = hash();
    const second = hash();
    const other = hash();
    await create(a.terminal1, a.oneBranchUser, other);
    await create(a.terminal1, a.admin, first);
    await create(a.terminal2, a.admin, second);
    await expect(redeem(first)).rejects.toSatisfy(hasCode('FA261'));
    expect(await redeem(second)).toEqual({ mustChangePassword: false });
    expect(await redeem(other)).toEqual({ mustChangePassword: false });
  });

  it('só sai para quem trabalha na filial do terminal e tem acesso à retaguarda', async () => {
    // Filial que a pessoa não atende, outro grupo, sem perfil e sem senha da retaguarda.
    await expect(create(a.terminal2, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA260'));
    await expect(create(a.terminal1, b.admin)).rejects.toSatisfy(hasCode('FA260'));
    await expect(create(a.terminal1, a.noBranchUser)).rejects.toSatisfy(hasCode('FA260'));
    await expect(create(a.terminal1, a.twoBranchesUser)).rejects.toSatisfy(hasCode('FA260'));
    await expect(create(a.terminal1, { id: '019a0000-0000-7000-8000-00000000ffff' })).rejects.toSatisfy(hasCode('FA260'));

    await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [a.oneBranchUser.id]);
    try {
      await expect(create(a.terminal1, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA260'));
    } finally {
      await ownerPool.query('UPDATE user_account SET is_active = true WHERE id = $1', [a.oneBranchUser.id]);
    }
    await ownerPool.query(`UPDATE user_credential SET locked_until = now() + interval '10 minutes' WHERE user_id = $1`, [a.admin.id]);
    try {
      await expect(create(a.terminal1, a.admin)).rejects.toSatisfy(hasCode('FA260'));
    } finally {
      await ownerPool.query('UPDATE user_credential SET locked_until = NULL WHERE user_id = $1', [a.admin.id]);
    }
  });

  it('pessoa que ficou inativa ou terminal bloqueado depois do pedido: o código não entra', async () => {
    const inactive = hash();
    await create(a.terminal1, a.oneBranchUser, inactive);
    await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [a.oneBranchUser.id]);
    try {
      await expect(redeem(inactive)).rejects.toSatisfy(hasCode('FA261'));
    } finally {
      await ownerPool.query('UPDATE user_account SET is_active = true WHERE id = $1', [a.oneBranchUser.id]);
    }

    const blocked = hash();
    await create(a.terminal1, a.admin, blocked);
    await ownerPool.query(`UPDATE terminal SET status = 'blocked' WHERE id = $1`, [a.terminal1.id]);
    try {
      await expect(redeem(blocked)).rejects.toSatisfy(hasCode('FA261'));
      // Terminal bloqueado também não pede código novo.
      await expect(create(a.terminal1, a.admin)).rejects.toSatisfy(hasCode('FA304'));
    } finally {
      await ownerPool.query(`UPDATE terminal SET status = 'active' WHERE id = $1`, [a.terminal1.id]);
    }
    expect(await redeem(blocked)).toEqual({ mustChangePassword: false });
  });

  it('só o terminal pede o código; o resumo é conferido e não sai pela view', async () => {
    await expect(asTerminal(null, 'SELECT app.create_web_access_link($1, $2, $3)', [a.admin.id, hash(), ''])).rejects.toSatisfy(hasCode('FA306'));
    await expect(as(a.admin, 'SELECT app.create_web_access_link($1, $2, $3)', [a.admin.id, hash(), ''])).rejects.toSatisfy(hasCode('FA306'));
    await expect(create(a.terminal1, a.admin, 'abc')).rejects.toSatisfy(hasCode('FA005'));
    await expect(create(a.terminal1, { id: null })).rejects.toSatisfy(hasCode('FA005'));

    await create(a.terminal1, a.oneBranchUser);
    // Quem consulta a auditoria vê de qual terminal veio; o resumo do código não sai.
    const seen = await as(a.admin, 'SELECT * FROM v_web_access_link WHERE user_id = $1 ORDER BY created_at DESC LIMIT 1', [a.oneBranchUser.id]);
    expect(seen[0]).toMatchObject({ user_id: a.oneBranchUser.id, terminal_id: a.terminal1.id, used_at: null, cancelled_at: null });
    expect(seen[0].code_hash).toBeUndefined();
    await expect(as(a.admin, 'SELECT code_hash FROM web_access_link')).rejects.toMatchObject({ code: '42501' });
    // Sem permissão de auditoria, e de outro grupo, nada aparece.
    expect(await as(a.oneBranchUser, 'SELECT 1 FROM v_web_access_link')).toEqual([]);
    expect(await as(b.admin, 'SELECT 1 FROM v_web_access_link')).toEqual([]);
  });
});
