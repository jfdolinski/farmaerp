import { pbkdf2Sync, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Código de vendas escolhido e regras do PIN por perfil (complexidade e prazo).

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const pinHash = (pin) => {
  const salt = randomBytes(16);
  return `pbkdf2-sha256$210000$${salt.toString('base64')}$${pbkdf2Sync(pin, salt, 210000, 32, 'sha256').toString('base64')}`;
};
const one = async (client, sql, params = []) => Object.values((await client.query(sql, params)).rows[0])[0];
const setCode = (client, userId, code) => client.query('SELECT app.set_user_sales_code($1, $2)', [userId, code]);
const codeOf = (client, userId) => client.query('SELECT code, sales_code FROM user_account WHERE id = $1', [userId]).then((r) => r.rows[0]);

describe('código de vendas', () => {
  it('a pessoa escolhe o código; ele não repete o de ninguém; o PDV recebe o escolhido', async () => {
    await asUser(a.admin.id, async (client) => {
      const target = a.oneBranchUser;
      const other = a.twoBranchesUser;
      const { code: sequential } = await codeOf(client, target.id);
      const { code: otherSequential } = await codeOf(client, other.id);
      await setCode(client, target.id, 4321);
      expect(await codeOf(client, target.id)).toMatchObject({ code: sequential, sales_code: '4321' });
      expect(Number(await one(client, 'SELECT app.user_display_code(u) FROM user_account u WHERE u.id = $1', [target.id]))).toBe(4321);
      // Repetido: o escolhido de outro e o sequencial de outro.
      await expectCode(client, () => setCode(client, other.id, 4321), 'FA638');
      await expectCode(client, () => setCode(client, other.id, sequential), 'FA638');
      await expectCode(client, () => setCode(client, target.id, otherSequential), 'FA638');
      // O próprio sequencial pode virar o escolhido.
      await setCode(client, other.id, otherSequential);
      // Fora da faixa.
      await expectCode(client, () => setCode(client, target.id, 0), 'FA639');
      await expectCode(client, () => setCode(client, target.id, 1_000_000_000), 'FA639');
      // Tirar volta ao sequencial.
      await setCode(client, target.id, null);
      expect(await codeOf(client, target.id)).toMatchObject({ sales_code: null });
      await setCode(client, target.id, 4321);
      // Quem não cadastra usuários não escolhe; outro grupo não alcança.
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.oneBranchUser.id]);
      await expectCode(client, () => setCode(client, other.id, 99), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => setCode(client, target.id, 98), 'FA002');
    });
  });

  it('o sequencial de um usuário novo pula o número que alguém escolheu; o PDV recebe o escolhido', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const { rows: [counter] } = await client.query(
        "SELECT last_value FROM code_counter WHERE economic_group_id = $1 AND entity = 'user' AND deleted_at IS NULL", [a.group.id],
      );
      const next = Number(counter.last_value) + 1;
      await client.query('UPDATE user_account SET sales_code = $2 WHERE id = $1', [a.oneBranchUser.id, next]);
      const { rows: [created] } = await client.query(
        'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING code', [a.group.id, 'Novo depois do escolhido'],
      );
      expect(Number(created.code)).toBe(next + 1);
      const { rows: [data] } = await client.query('SELECT data FROM app.pdv_user_data($1, ARRAY[$2]::uuid[])', [a.branch1.id, a.oneBranchUser.id]);
      expect(data.data).toMatchObject({ code: next, pin_policy: { complexity: 'simple', max_age_days: null }, pin_set_at: null });
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('regras do PIN por perfil', () => {
  it('cada perfil tem complexidade e prazo; vale o mais forte e o mais curto; o histórico guarda os últimos PINs', async () => {
    await asUser(a.admin.id, async (client) => {
      const target = a.twoBranchesUser;
      const policy = (userId) => client.query('SELECT * FROM app.user_pin_policy_checked($1)', [userId]).then((r) => r.rows[0]);
      // Só o perfil de consulta: simples, sem prazo (o padrão).
      expect(await policy(target.id)).toEqual({ complexity: 'simple', max_age_days: null });
      await client.query("SELECT app.set_role_pin_policy($1, 'medium', 90)", [a.viewer.id]);
      expect(await policy(target.id)).toEqual({ complexity: 'medium', max_age_days: 90 });
      // Um segundo perfil, mais forte e com prazo mais curto: vale o dele.
      const role = await one(client, "SELECT app.create_role('Caixa forte', NULL, ARRAY[]::text[])");
      await client.query("SELECT app.set_role_pin_policy($1, 'strong', 30)", [role]);
      const assignment = await one(client, 'SELECT app.assign_role($1, $2, NULL)', [target.id, role]);
      // Mais curto de um lado, mais forte do outro: as duas pontas valem.
      await client.query("SELECT app.set_role_pin_policy($1, 'strong', 120)", [role]);
      expect(await policy(target.id)).toEqual({ complexity: 'strong', max_age_days: 90 });
      // Sem prazo num perfil não apaga o prazo do outro.
      await client.query("SELECT app.set_role_pin_policy($1, 'simple', NULL)", [role]);
      expect(await policy(target.id)).toEqual({ complexity: 'medium', max_age_days: 90 });
      // Perfil tirado da pessoa não vale mais.
      await client.query("SELECT app.set_role_pin_policy($1, 'strong', 10)", [role]);
      expect(await policy(target.id)).toEqual({ complexity: 'strong', max_age_days: 10 });
      await client.query('SELECT app.unassign_role($1)', [assignment]);
      expect(await policy(target.id)).toEqual({ complexity: 'medium', max_age_days: 90 });
      await client.query('SELECT app.assign_role($1, $2, NULL)', [target.id, role]);
      await client.query("SELECT app.set_role_pin_policy($1, 'simple', NULL)", [role]);
      // Inválido e sem permissão.
      await expectCode(client, () => client.query("SELECT app.set_role_pin_policy($1, 'facil', NULL)", [role]), 'FA640');
      await expectCode(client, () => client.query("SELECT app.set_role_pin_policy($1, 'simple', 0)", [role]), 'FA640');
      await expectCode(client, () => client.query("SELECT app.set_role_pin_policy($1, 'simple', 4000)", [role]), 'FA640');

      // Histórico: os 3 últimos, do mais novo para o mais velho.
      const hashes = ['1111', '2222', '3333', '4444'].map(pinHash);
      for (const hash of hashes) await client.query("SELECT app.set_user_pin($1, $2, '127.0.0.1')", [target.id, hash]);
      const context = await one(client, 'SELECT app.user_pin_check_context($1)', [target.id]);
      expect(context).toEqual({ complexity: 'medium', max_age_days: 90, recent: [hashes[3], hashes[2], hashes[1]] });
      // O aplicativo não lê o histórico direto.
      await client.query('SAVEPOINT h');
      await expect(client.query('SELECT count(*) FROM v_user_pin_history')).rejects.toThrow(/permission denied/);
      await client.query('ROLLBACK TO h');
      // O PDV recebe a regra e a data do PIN.
      const { rows: [data] } = await ownerPool.query('SELECT data FROM app.pdv_user_data($1, ARRAY[$2]::uuid[])', [a.branch1.id, target.id]);
      expect(data.data).toHaveProperty('pin_policy');
      expect(data.data).toHaveProperty('pin_set_at');

      await client.query("SELECT set_config('app.user_id', $1, true)", [a.oneBranchUser.id]);
      await expectCode(client, () => client.query("SELECT app.set_role_pin_policy($1, 'simple', NULL)", [role]), 'FA002');
      await expectCode(client, () => client.query('SELECT app.user_pin_check_context($1)', [target.id]), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => client.query("SELECT app.set_role_pin_policy($1, 'simple', NULL)", [role]), 'FA002');
    });
  });
});

describe('PIN trocado pelo PDV', () => {
  it('o terminal lê a regra e o hash da pessoa da filial dele e grava o PIN novo; de fora da filial, não', async () => {
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await setUser(client, a.admin.id);
      // Pessoa com perfil só na filial 1.
      const person = a.oneBranchUser;
      const first = pinHash('2580');
      await client.query("SELECT app.set_user_pin($1, $2, '127.0.0.1')", [person.id, first]);
      await client.query("SELECT set_config('app.user_id', '', true)");
      await setTerminal(client, a.terminal1.id);
      const context = await one(client, 'SELECT app.terminal_pin_context($1)', [person.id]);
      expect(context).toMatchObject({ pin_hash: first, complexity: 'simple', max_age_days: null, recent: [first] });
      const next = pinHash('1397');
      const at = await one(client, 'SELECT app.terminal_set_user_pin($1, $2)', [person.id, next]);
      expect(at).toBeInstanceOf(Date);
      expect((await one(client, 'SELECT app.terminal_pin_context($1)', [person.id])).recent).toEqual([next, first]);
      // Só os 3 últimos.
      const third = pinHash('4682');
      const fourth = pinHash('7193');
      await client.query('SELECT app.terminal_set_user_pin($1, $2)', [person.id, third]);
      await client.query('SELECT app.terminal_set_user_pin($1, $2)', [person.id, fourth]);
      expect((await one(client, 'SELECT app.terminal_pin_context($1)', [person.id])).recent).toEqual([fourth, third, next]);
      // Terminal de outra filial, e o terminal sem pessoa de fora.
      await setTerminal(client, a.terminal2.id);
      await expectCode(client, () => client.query('SELECT app.terminal_pin_context($1)', [person.id]), 'FA006');
      await expectCode(client, () => client.query('SELECT app.terminal_set_user_pin($1, $2)', [person.id, pinHash('5555')]), 'FA006');
      await setTerminal(client, a.terminal1.id);
      await expectCode(client, () => client.query('SELECT app.terminal_pin_context($1)', [b.admin.id]), 'FA006');
      // Sem terminal, nada.
      await setTerminal(client, null);
      await setUser(client, a.admin.id);
      await client.query('SAVEPOINT s');
      await expect(client.query('SELECT app.terminal_pin_context($1)', [person.id])).rejects.toThrow();
      await client.query('ROLLBACK TO s');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
