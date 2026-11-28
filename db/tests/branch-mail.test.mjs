import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// E-mail da filial (parte 1): conta por filial, senha cifrada que não volta, funções só com senha,
// teste de conexão e o histórico de cada mudança.

let a;
let b;
let manager;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Gerente e-mail'])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [manager.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
});
afterAll(closePools);

const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asWho = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.terminal_id', '', true)", [user.id]);
const one = async (client, sql, params = []) => Object.values((await client.query(sql, params)).rows[0])[0];
const GOOGLE = { smtp_host: 'smtp.gmail.com', smtp_port: 587, imap_host: 'imap.gmail.com', imap_port: 993 };
const save = (client, branch, data) => client.query('SELECT app.save_branch_mail_account($1, $2::jsonb)', [branch, JSON.stringify(data)]);
const setPassword = (client, branch, bytes = Buffer.alloc(40, 7)) => client.query('SELECT app.set_branch_mail_password($1, $2)', [branch, bytes]);
const accounts = (client) => one(client, 'SELECT app.branch_mail_accounts()');
const of = async (client, branch) => (await accounts(client)).find((row) => row.branch_id === branch);

describe('conta de e-mail da filial', () => {
  it('salva por filial, guarda a senha sem mostrar, só liga as funções com senha e registra o histórico', async () => {
    await asUser(a.admin.id, async (client) => {
      expect((await of(client, a.branch1.id)).account).toBeNull();
      // Senha e teste antes da conta: pede o endereço primeiro.
      await expectCode(client, () => setPassword(client, a.branch1.id), 'FA624');
      await expectCode(client, () => client.query('SELECT * FROM app.branch_mail_test_context($1)', [a.branch1.id]), 'FA624');
      await expectCode(client, () => client.query('SELECT app.record_branch_mail_test($1, true, NULL)', [a.branch1.id]), 'FA624');
      // Ligar função sem senha não pode.
      await expectCode(client, () => save(client, a.branch1.id, { address: 'loja1@gmail.com', ...GOOGLE, fetch_invoices: true }), 'FA623');
      await save(client, a.branch1.id, { address: '  Loja1@Gmail.com ', ...GOOGLE });
      expect((await of(client, a.branch1.id)).account).toMatchObject({
        address: 'loja1@gmail.com', ...GOOGLE, password_set_at: null, send_corrections: false, fetch_invoices: false, send_purchases: false, last_test_at: null,
      });
      await expectCode(client, () => save(client, a.branch1.id, { address: 'loja1@gmail.com', ...GOOGLE, send_purchases: true }), 'FA623');

      await setPassword(client, a.branch1.id);
      await save(client, a.branch1.id, { address: 'loja1@gmail.com', ...GOOGLE, send_corrections: true, fetch_invoices: true });
      await client.query('SELECT app.record_branch_mail_test($1, false, $2)', [a.branch1.id, 'FA625']);
      await client.query('SELECT app.record_branch_mail_test($1, true, NULL)', [a.branch1.id]);
      const row = await of(client, a.branch1.id);
      expect(row.account).toMatchObject({ send_corrections: true, fetch_invoices: true, send_purchases: false, password_set_at: expect.any(String), last_test_ok: true, last_test_code: null });
      // Histórico do mais novo para o mais antigo, com quem fez; a senha nunca aparece.
      expect(row.history.map((event) => event.kind)).toEqual(['tested', 'tested', 'changed', 'password_set', 'created']);
      expect(row.history[0]).toMatchObject({ detail: { ok: true }, user_name: a.admin.name });
      expect(row.history[1].detail).toEqual({ ok: false, code: 'FA625' });
      expect(row.history[2].detail).toEqual({ send_corrections: { from: false, to: true }, fetch_invoices: { from: false, to: true } });
      expect(JSON.stringify(row)).not.toMatch(/encrypted|password"/);
      // A API pega a senha cifrada para testar.
      const context = (await client.query('SELECT * FROM app.branch_mail_test_context($1)', [a.branch1.id])).rows[0];
      expect(context).toMatchObject({ address: 'loja1@gmail.com', smtp_port: 587, imap_port: 993 });
      expect(Buffer.compare(context.encrypted_password, Buffer.alloc(40, 7))).toBe(0);

      // Trocar o servidor apaga o resultado do teste; trocar só as funções, não.
      await save(client, a.branch1.id, { address: 'loja1@gmail.com', ...GOOGLE, send_corrections: false, fetch_invoices: true });
      expect((await of(client, a.branch1.id)).account.last_test_ok).toBe(true);
      await save(client, a.branch1.id, { address: 'loja1@gmail.com', ...GOOGLE, imap_port: 143, fetch_invoices: true });
      expect((await of(client, a.branch1.id)).account).toMatchObject({ last_test_at: null, last_test_ok: null, imap_port: 143 });
      await client.query('SELECT app.record_branch_mail_test($1, true, NULL)', [a.branch1.id]);
      // Senha nova também apaga o teste.
      await setPassword(client, a.branch1.id, Buffer.alloc(50, 9));
      expect((await of(client, a.branch1.id)).account).toMatchObject({ last_test_ok: null });

      // A outra filial tem a própria conta, separada.
      await save(client, a.branch2.id, { address: 'loja2@gmail.com', ...GOOGLE });
      expect((await of(client, a.branch2.id)).account.address).toBe('loja2@gmail.com');
      expect((await of(client, a.branch1.id)).account.address).toBe('loja1@gmail.com');
    });
  });

  it('recusa dados inválidos com código próprio', async () => {
    await asUser(a.admin.id, async (client) => {
      const bad = [
        { address: 'sem-arroba', ...GOOGLE },
        { address: 'a@b', ...GOOGLE },
        { address: 'loja@gmail.com', ...GOOGLE, smtp_host: 'smtp gmail.com' },
        { address: 'loja@gmail.com', ...GOOGLE, imap_host: '-imap.gmail.com' },
        { address: 'loja@gmail.com', ...GOOGLE, smtp_port: 0 },
        { address: 'loja@gmail.com', ...GOOGLE, imap_port: 70000 },
        { address: 'loja@gmail.com', ...GOOGLE, smtp_port: 'muito' },
        { address: 'loja@gmail.com', ...GOOGLE, fetch_invoices: 'sim' },
        { ...GOOGLE },
      ];
      for (const data of bad) await expectCode(client, () => save(client, a.branch1.id, data), 'FA622');
      await expectCode(client, () => client.query("SELECT app.save_branch_mail_account($1, '[]'::jsonb)", [a.branch1.id]), 'FA622');
      await save(client, a.branch1.id, { address: 'loja@gmail.com', ...GOOGLE });
      await expectCode(client, () => setPassword(client, a.branch1.id, Buffer.alloc(10)), 'FA622');
      await expectCode(client, () => client.query('SELECT app.record_branch_mail_test($1, true, $2)', [a.branch1.id, 'FA625']), 'FA622');
      await expectCode(client, () => client.query('SELECT app.record_branch_mail_test($1, false, $2)', [a.branch1.id, 'erro']), 'FA622');
      await expectCode(client, () => client.query('SELECT app.record_branch_mail_test($1, NULL, NULL)', [a.branch1.id]), 'FA622');
    });
  });

  it('só quem tem mail.manage na filial configura; a senha não sai pela view; outro grupo não vê', async () => {
    await asUser(a.admin.id, async (client) => {
      await save(client, a.branch1.id, { address: 'loja1@gmail.com', ...GOOGLE });
      await setPassword(client, a.branch1.id);
      // A coluna da senha não é legível pelo aplicativo.
      const columns = (await client.query('SELECT * FROM v_branch_mail_account LIMIT 0')).fields.map((f) => f.name);
      expect(columns).not.toContain('encrypted_password');
      await client.query('SAVEPOINT s');
      await expect(client.query('SELECT encrypted_password FROM branch_mail_account')).rejects.toThrow(/permission denied/);
      await client.query('ROLLBACK TO s');

      await asWho(client, manager);
      await expectCode(client, () => accounts(client), 'FA002');
      await expectCode(client, () => save(client, a.branch1.id, { address: 'gerente@gmail.com', ...GOOGLE }), 'FA002');
      await expectCode(client, () => setPassword(client, a.branch1.id), 'FA002');
      await expectCode(client, () => client.query('SELECT * FROM app.branch_mail_test_context($1)', [a.branch1.id]), 'FA002');
      await expectCode(client, () => client.query('SELECT app.record_branch_mail_test($1, true, NULL)', [a.branch1.id]), 'FA002');
      expect((await client.query('SELECT count(*)::int AS n FROM v_branch_mail_account')).rows[0].n).toBe(0);

      await asWho(client, b.admin);
      expect((await accounts(client)).map((row) => row.branch_id)).not.toContain(a.branch1.id);
      await expectCode(client, () => save(client, a.branch1.id, { address: 'invasor@gmail.com', ...GOOGLE }), 'FA006');
      await expectCode(client, () => client.query('SELECT * FROM app.branch_mail_test_context($1)', [a.branch1.id]), 'FA006');
      expect((await client.query('SELECT count(*)::int AS n FROM v_branch_mail_event WHERE branch_id = $1', [a.branch1.id])).rows[0].n).toBe(0);
    });
    const { rows } = await ownerPool.query(
      `SELECT r.name FROM role_permission rp JOIN role r ON r.id = rp.role_id JOIN permission p ON p.id = rp.permission_id
        WHERE p.code = 'mail.manage' AND rp.deleted_at IS NULL`,
    );
    expect(rows).toEqual([]);
  });
});

describe('regras na tabela', () => {
  it('nenhuma função liga sem senha e o histórico não muda, por qualquer caminho', async () => {
    await asOwner(async (client) => {
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      const id = await one(client,
        `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port)
         VALUES ($1, $2, 'loja@gmail.com', 'smtp.gmail.com', 587, 'imap.gmail.com', 993) RETURNING id`, [a.group.id, a.branch1.id]);
      await expectCode(client, () => client.query('UPDATE branch_mail_account SET send_corrections = true WHERE id = $1', [id]), 'FA623');
      await expectCode(client, () => client.query('UPDATE branch_mail_account SET encrypted_password = $2 WHERE id = $1', [id, Buffer.alloc(40)]), 'FA622');
      await expectCode(client, () => client.query("UPDATE branch_mail_account SET last_test_at = now() WHERE id = $1", [id]), 'FA622');
      await expectCode(client, () => client.query("UPDATE branch_mail_account SET last_test_at = now(), last_test_ok = true, last_test_code = 'FA625' WHERE id = $1", [id]), 'FA622');
      await expectCode(client, () => client.query("UPDATE branch_mail_account SET address = 'Loja@gmail.com' WHERE id = $1", [id]), 'FA622');
      await expectCode(client, () => client.query("UPDATE branch_mail_account SET branch_id = $2 WHERE id = $1", [id, a.branch2.id]), 'FA104');
      await expectCode(client, () =>
        client.query(`INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port)
                      VALUES ($1, $2, 'outra@gmail.com', 'smtp.gmail.com', 587, 'imap.gmail.com', 993)`, [a.group.id, a.branch1.id]), 'FA622');
      await client.query("UPDATE branch_mail_account SET smtp_port = 465 WHERE id = $1", [id]);
      const events = (await client.query('SELECT kind, detail FROM branch_mail_event WHERE account_id = $1 ORDER BY occurred_at, id', [id])).rows;
      expect(events).toEqual([
        { kind: 'created', detail: expect.objectContaining({ address: 'loja@gmail.com', smtp_port: 587 }) },
        { kind: 'changed', detail: { smtp_port: { from: 587, to: 465 } } },
      ]);
      // Mudança sem efeito nos campos não gera histórico.
      await client.query('UPDATE branch_mail_account SET smtp_port = 465 WHERE id = $1', [id]);
      expect(await one(client, 'SELECT count(*)::int FROM branch_mail_event WHERE account_id = $1', [id])).toBe(2);
      await expectCode(client, () => client.query("UPDATE branch_mail_event SET kind = 'tested' WHERE account_id = $1", [id]), 'FA104');
      await expectCode(client, () => client.query('UPDATE branch_mail_event SET deleted_at = now() WHERE account_id = $1', [id]), 'FA104');

      // Quem tem mail.manage só na filial 1 vê só a filial 1, mesmo enxergando as duas.
      const role = await one(client, "INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só e-mail') RETURNING id", [a.group.id]);
      await client.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'mail.manage'", [role]);
      const mailUser = await one(client, "INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Só e-mail') RETURNING id", [a.group.id]);
      await client.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2), ($1, $3)', [mailUser, a.branch1.id, a.branch2.id]);
      await client.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [mailUser, role, a.branch1.id]);
      await client.query("SELECT set_config('app.user_id', $1, true)", [mailUser]);
      expect((await one(client, 'SELECT app.branch_mail_accounts()')).map((row) => row.branch_id)).toEqual([a.branch1.id]);
    });
  });
});
