import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Plataforma: empresa nova como cliente separado. Ninguém de um cliente vê dado do outro.

let a;
let b;
const tag = () => randomBytes(4).toString('hex');

// CNPJ de teste, gerado ao acaso.
function cnpj() {
  const base = Array.from({ length: 12 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const weights = digits.length === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    const rest = digits.reduce((sum, d, i) => sum + d * weights[i], 0) % 11;
    return rest < 2 ? 0 : 11 - rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}

async function asUser(user, fn, { commit = false } = {}) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    const result = await fn(client);
    await client.query(commit ? 'COMMIT' : 'ROLLBACK');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}

const tenantData = (overrides = {}) => ({
  groupName: `Farmácia ${tag()}`, cnpj: cnpj(), legalName: 'Farmácia Teste Ltda', tradeName: 'Farmácia Teste',
  branch: { name: 'MATRIZ', state: 'SP', city: 'São Paulo' },
  admin: { name: 'Dona da Farmácia', email: `dona-${tag()}@farmacia.test` },
  ...overrides,
});
const createTenant = (user, data = tenantData(), hash = 'hash-de-teste') => asUser(user, (client) =>
  client.query('SELECT app.create_tenant($1::jsonb, $2) AS r', [JSON.stringify(data), hash]).then((r) => r.rows[0].r), { commit: true });

let platform;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  platform = a.admin;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(closePools);

describe('plataforma', () => {
  it('só o administrador da plataforma cadastra; o cliente nasce com perfis, empresa, filial e administrador', async () => {
    await expect(createTenant(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(createTenant(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    const data = tenantData();
    const created = await createTenant(platform, data);
    const group = (await ownerPool.query('SELECT * FROM economic_group WHERE id = $1', [created.groupId])).rows[0];
    expect(group.name).toBe(data.groupName.toUpperCase());
    const roles = (await ownerPool.query('SELECT name FROM role WHERE economic_group_id = $1 ORDER BY name', [created.groupId])).rows.map((r) => r.name);
    expect(roles).toEqual(['ADMINISTRADOR', 'BALCONISTA', 'FARMACÊUTICO', 'GERENTE', 'OPERADOR DE CAIXA']);
    const company = (await ownerPool.query('SELECT * FROM company WHERE id = $1', [created.companyId])).rows[0];
    expect(company).toMatchObject({ economic_group_id: created.groupId, cnpj_root: data.cnpj.slice(0, 8), trade_name: 'FARMÁCIA TESTE' });
    const branch = (await ownerPool.query('SELECT * FROM branch WHERE id = $1', [created.branchId])).rows[0];
    expect(branch).toMatchObject({ company_id: created.companyId, cnpj: data.cnpj, name: 'MATRIZ', state: 'SP' });
    const admin = (await ownerPool.query('SELECT * FROM user_account WHERE id = $1', [created.adminId])).rows[0];
    expect(admin).toMatchObject({ economic_group_id: created.groupId, email: data.admin.email, name: 'DONA DA FARMÁCIA' });
    expect((await ownerPool.query('SELECT must_change_password, password_hash FROM user_credential WHERE user_id = $1', [created.adminId])).rows[0])
      .toEqual({ must_change_password: true, password_hash: 'hash-de-teste' });
    const permissions = (await ownerPool.query('SELECT app.user_permission_codes($1) AS p', [created.adminId])).rows[0].p;
    expect(permissions).toContain('structure.manage');
    // O administrador da empresa nova não administra a plataforma.
    const newAdmin = { id: created.adminId };
    expect(await asUser(newAdmin, (client) => client.query('SELECT app.is_platform_admin() AS p').then((r) => r.rows[0].p))).toBe(false);
    await expect(asUser(newAdmin, (client) => client.query('SELECT * FROM app.list_tenants()'))).rejects.toSatisfy(hasCode('FA002'));
  });

  it('dados obrigatórios, CNPJ e e-mail sem repetir', async () => {
    await expect(createTenant(platform, tenantData({ groupName: ' ' }))).rejects.toSatisfy(hasCode('FA847'));
    await expect(createTenant(platform, tenantData({ admin: { name: 'X', email: '' } }))).rejects.toSatisfy(hasCode('FA848'));
    await expect(createTenant(platform, tenantData({ admin: { name: '', email: 'x@y.test' } }))).rejects.toSatisfy(hasCode('FA848'));
    await expect(createTenant(platform, tenantData({ cnpj: '11111111111111' }))).rejects.toSatisfy(hasCode('FA211'));
    await expect(createTenant(platform, tenantData(), ' ')).rejects.toSatisfy(hasCode('FA005'));
    const first = tenantData();
    await createTenant(platform, first);
    await expect(createTenant(platform, tenantData({ cnpj: first.cnpj }))).rejects.toSatisfy(hasCode('FA213'));
    await expect(createTenant(platform, tenantData({ admin: { name: 'Outra', email: first.admin.email.toUpperCase() } })))
      .rejects.toSatisfy(hasCode('FA406'));
    // Nada fica pela metade: o grupo da tentativa recusada não existe.
    const groups = (await ownerPool.query('SELECT count(*)::int AS n FROM economic_group WHERE name = upper($1)', [first.groupName])).rows[0].n;
    expect(groups).toBe(1);
  });

  it('a lista mostra só o que identifica cada cliente', async () => {
    const data = tenantData();
    const created = await createTenant(platform, data);
    const rows = await asUser(platform, (client) => client.query('SELECT * FROM app.list_tenants()').then((r) => r.rows));
    const row = rows.find((r) => r.group_id === created.groupId);
    expect(row).toMatchObject({
      name: data.groupName.toUpperCase(), branch_count: 1, user_count: 1, admin_email: data.admin.email,
      companies: [{ legal_name: 'FARMÁCIA TESTE LTDA', trade_name: 'FARMÁCIA TESTE', cnpj_root: data.cnpj.slice(0, 8) }],
    });
    expect(Object.keys(row).sort()).toEqual(['admin_email', 'branch_count', 'companies', 'created_at', 'group_id', 'name', 'user_count']);
  });

  it('nenhuma tabela mostra a um cliente o que é do outro', async () => {
    const created = await createTenant(platform);
    const tenantAdmin = { id: created.adminId };
    const tables = (await ownerPool.query(`
      SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname = 'public' AND c.relkind IN ('r', 'v')
         AND EXISTS (SELECT 1 FROM pg_attribute at WHERE at.attrelid = c.oid AND at.attname = 'economic_group_id' AND NOT at.attisdropped)
       ORDER BY 1`)).rows.map((r) => r.relname);
    expect(tables.length).toBeGreaterThan(50);
    const leaks = async (user, ownGroup) => asUser(user, async (client) => {
      const found = [];
      for (const table of tables) {
        await client.query('SAVEPOINT s');
        try {
          const { rows } = await client.query(`SELECT count(*)::int AS n FROM public.${table} WHERE economic_group_id <> $1`, [ownGroup]);
          if (rows[0].n > 0) found.push(table);
        } catch (error) {
          // Tabela que a API não lê direto (só pelas funções): também não vaza.
          if (error.code !== '42501') throw error;
        }
        await client.query('ROLLBACK TO s');
      }
      return found;
    });
    expect(await leaks(tenantAdmin, created.groupId)).toEqual([]);
    expect(await leaks(a.admin, a.group.id)).toEqual([]);
    // Filiais e terminais (sem a coluna do grupo) também não aparecem.
    const branches = await asUser(tenantAdmin, (client) => client.query('SELECT id FROM public.branch').then((r) => r.rows.map((x) => x.id)));
    expect(branches).toEqual([created.branchId]);
    const terminals = await asUser(tenantAdmin, (client) => client.query('SELECT count(*)::int AS n FROM public.terminal').then((r) => r.rows[0].n));
    expect(terminals).toBe(0);
    // E as funções de lista da retaguarda.
    const lists = await asUser(tenantAdmin, async (client) => ({
      customers: (await client.query("SELECT * FROM app.list_credit_accounts('all', NULL)")).rows.length,
      conflicts: (await client.query('SELECT * FROM app.list_sync_conflicts(NULL, NULL)')).rows.length,
      policies: (await client.query('SELECT branch_id FROM app.list_credit_policies()')).rows.map((r) => r.branch_id),
    }));
    expect(lists).toEqual({ customers: 0, conflicts: 0, policies: [created.branchId] });
  });
});

describe('administrador da plataforma vendo um cliente', () => {
  const session = async (user) => {
    const hash = randomBytes(32).toString('hex');
    await ownerPool.query('INSERT INTO user_session (user_id, token_hash) VALUES ($1, $2)', [user.id, hash]);
    return hash;
  };
  const enter = (user, hash, group, change = false, reason = null) =>
    asUser(user, (c) => c.query('SELECT app.enter_tenant($1, $2, $3, $4)', [hash, group, change, reason]), { commit: true });
  const leave = (user, hash) => asUser(user, (c) => c.query('SELECT app.leave_tenant($1)', [hash]), { commit: true });
  const validate = async (hash) => (await ownerPool.query('SELECT app.validate_session($1) AS r', [hash])).rows[0].r;
  const log = (user) => asUser(user, (c) => c.query('SELECT * FROM app.list_platform_access()').then((r) => r.rows));
  const age = (hash, interval) => ownerPool.query(
    `UPDATE platform_access SET started_at = now() - $2::interval WHERE ended_at IS NULL AND session_id = (SELECT id FROM user_session WHERE token_hash = $1)`, [hash, interval]);

  it('usa o acesso do administrador do cliente, com o nome de quem entrou, e volta ao sair', async () => {
    const created = await createTenant(platform);
    const hash = await session(platform);
    const other = await session(platform);
    const own = await validate(hash);
    await enter(platform, hash, created.groupId);
    const seen = await validate(hash);
    expect(seen).toMatchObject({
      userId: created.adminId, name: own.name, email: own.email, platformAdmin: false, mustChangePassword: false,
      viewing: { actorId: platform.id, endsAt: expect.any(String) },
    });
    expect(seen.permissions).toContain('structure.manage');
    // Outra sessão da mesma pessoa continua na própria empresa.
    expect(await validate(other)).toEqual(own);
    // O cliente vê a entrada; outro cliente, não.
    expect(await log({ id: created.adminId })).toMatchObject([{ user_name: own.name, ended_at: null }]);
    expect(await log(b.admin)).toEqual([]);
    // Trocar de cliente encerra o anterior: um de cada vez.
    const second = await createTenant(platform);
    await enter(platform, hash, second.groupId);
    expect((await validate(hash)).userId).toBe(second.adminId);
    expect((await log({ id: created.adminId }))[0].ended_at).not.toBeNull();
    await leave(platform, hash);
    expect(await validate(hash)).toEqual(own);
    expect((await log({ id: second.adminId }))[0].ended_at).not.toBeNull();
  });

  it('só o administrador da plataforma, na própria sessão, e só em cliente que existe e tem administrador', async () => {
    const created = await createTenant(platform);
    const hash = await session(platform);
    const theirs = await session(b.admin);
    await expect(enter(b.admin, theirs, created.groupId)).rejects.toSatisfy(hasCode('FA002'));
    await expect(enter(platform, theirs, created.groupId)).rejects.toSatisfy(hasCode('FA006'));
    await expect(enter(platform, hash, created.adminId)).rejects.toSatisfy(hasCode('FA006'));
    await expect(enter(platform, hash, a.group.id)).rejects.toSatisfy(hasCode('FA525'));
    await enter(platform, hash, created.groupId);
    // Ninguém encerra a entrada de outra pessoa.
    await leave(b.admin, hash);
    expect((await validate(hash)).userId).toBe(created.adminId);
    const empty = (await ownerPool.query('INSERT INTO economic_group (name) VALUES ($1) RETURNING id', [`Vazio ${tag()}`])).rows[0].id;
    await expect(enter(platform, hash, empty)).rejects.toSatisfy(hasCode('FA524'));
    await expect(asUser(platform, (c) => c.query('SELECT app.tenant_admin($1)', [created.groupId]))).rejects.toSatisfy(hasCode('FA002'));
  });

  it('termina em 2 horas, e na hora para quem deixa de administrar a plataforma', async () => {
    const created = await createTenant(platform);
    const hash = await session(platform);
    await enter(platform, hash, created.groupId);
    await ownerPool.query('ALTER TABLE platform_access DISABLE TRIGGER block_immutable_columns');
    try {
      await age(hash, '1 hour 59 minutes');
      expect((await validate(hash)).userId).toBe(created.adminId);
      await age(hash, '2 hours 1 minute');
      expect((await validate(hash)).userId).toBe(platform.id);
    } finally {
      await ownerPool.query('ALTER TABLE platform_access ENABLE TRIGGER block_immutable_columns');
    }
    expect((await log({ id: created.adminId }))[0].ended_at).not.toBeNull();

    await enter(platform, hash, created.groupId);
    await ownerPool.query('UPDATE platform_admin SET deleted_at = now() WHERE user_id = $1', [platform.id]);
    try {
      expect(await validate(hash)).toMatchObject({ userId: platform.id, platformAdmin: false });
      expect(await validate(hash)).not.toHaveProperty('viewing');
    } finally {
      await ownerPool.query('UPDATE platform_admin SET deleted_at = NULL WHERE user_id = $1', [platform.id]);
    }
    // Sair da conta também encerra.
    expect((await log({ id: created.adminId }))[0].ended_at).toBeNull();
    await ownerPool.query('SELECT app.end_session($1, $2)', [hash, '']);
    expect((await log({ id: created.adminId }))[0].ended_at).not.toBeNull();
  });

  it('a lista exige ver usuários, e o registro não muda', async () => {
    const created = await createTenant(platform);
    const hash = await session(platform);
    await enter(platform, hash, created.groupId);
    await expect(log(b.noBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser({ id: created.adminId }, (c) => c.query('SELECT * FROM platform_access'))).rejects.toSatisfy(hasCode('FA002'));
    await expect(ownerPool.query("UPDATE platform_access SET user_name = 'x'")).rejects.toBeTruthy();
  });

  it('para alterar: pede o motivo, e tudo fica com o nome de quem entrou, que não conta nem entra no PDV', async () => {
    const created = await createTenant(platform);
    const hash = await session(platform);
    for (const reason of [null, ' abc ', 'x'.repeat(201)]) {
      await expect(enter(platform, hash, created.groupId, true, reason)).rejects.toSatisfy(hasCode('FA526'));
    }
    await enter(platform, hash, created.groupId, true, ' Configuração inicial ');
    const me = await validate(hash);
    expect(me).toMatchObject({ platformAdmin: false, viewing: { actorId: platform.id, canChange: true } });
    expect(me.userId).not.toBe(created.adminId);
    expect(me.permissions).toContain('structure.manage');
    const support = { id: me.userId };
    expect((await log({ id: created.adminId }))[0]).toMatchObject({ can_change: true, reason: 'Configuração inicial' });

    // Altera de verdade, com o usuário dele.
    await asUser(support, (c) => c.query("UPDATE branch SET name = 'MATRIZ NOVA' WHERE id = $1", [created.branchId]), { commit: true });
    const branch = (await ownerPool.query('SELECT name, updated_by FROM branch WHERE id = $1', [created.branchId])).rows[0];
    expect(branch).toEqual({ name: 'MATRIZ NOVA', updated_by: support.id });
    const name = await asUser({ id: created.adminId }, (c) => c.query('SELECT name FROM v_user_account WHERE id = $1', [support.id]).then((r) => r.rows[0].name));
    expect(name).toBe(`${me.name} (SURI)`);
    // Só daquele cliente.
    expect(await asUser(support, (c) => c.query('SELECT count(*)::int AS n FROM branch WHERE id <> $1', [created.branchId]).then((r) => r.rows[0].n))).toBe(0);

    // A segunda entrada usa o mesmo usuário; só ver volta ao administrador do cliente.
    await enter(platform, hash, created.groupId, true, 'De novo aqui');
    expect((await validate(hash)).userId).toBe(support.id);
    await enter(platform, hash, created.groupId, false, 'ignorado');
    expect(await validate(hash)).toMatchObject({ userId: created.adminId, viewing: { canChange: false } });
    expect((await log({ id: created.adminId }))[0].reason).toBeNull();

    // Não conta como usuário nem administrador do cliente, e não desce para o PDV.
    const row = (await asUser(platform, (c) => c.query('SELECT * FROM app.list_tenants()').then((r) => r.rows))).find((r) => r.group_id === created.groupId);
    expect(row.user_count).toBe(1);
    // Mesmo se o usuário da plataforma for o mais antigo.
    await ownerPool.query('ALTER TABLE user_account DISABLE TRIGGER USER');
    try {
      await ownerPool.query("UPDATE user_account SET created_at = now() - interval '1 year' WHERE id = $1", [support.id]);
    } finally {
      await ownerPool.query('ALTER TABLE user_account ENABLE TRIGGER USER');
    }
    await enter(platform, hash, created.groupId);
    expect((await validate(hash)).userId).toBe(created.adminId);
    await expect(ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [created.adminId])).rejects.toSatisfy(hasCode('FA405'));
    const pdv = (await ownerPool.query('SELECT * FROM app.pdv_user_data($1, $2)', [created.branchId, [support.id, created.adminId]])).rows;
    expect(pdv.find((r) => r.id === support.id).data).toBeNull();
    expect(pdv.find((r) => r.id === created.adminId).data).not.toBeNull();
  });

  it('para alterar: senha, PIN e e-mail do administrador e notas fiscais ficam fora; o cliente não muda o usuário da plataforma', async () => {
    const created = await createTenant(platform);
    const hash = await session(platform);
    await enter(platform, hash, created.groupId, true, 'Configuração inicial');
    const support = { id: (await validate(hash)).userId };
    const client = { id: created.adminId };
    const run = (user, sql, params = []) => asUser(user, (c) => c.query(sql, params));
    // Direto na tabela, sem a permissão da API no caminho: só os gatilhos.
    const direct = async (user, sql, params) => {
      const c = await ownerPool.connect();
      try {
        await c.query('BEGIN');
        await c.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
        await c.query(sql, params);
      } finally {
        await c.query('ROLLBACK');
        c.release();
      }
    };
    await expect(run(support, 'SELECT app.set_temporary_password($1, $2, $3)', [client.id, 'x', ''])).rejects.toSatisfy(hasCode('FA528'));
    await expect(run(support, "UPDATE user_account SET email = 'outro@x.test' WHERE id = $1", [client.id])).rejects.toSatisfy(hasCode('FA528'));
    await expect(run(support, 'UPDATE user_account SET is_active = false WHERE id = $1', [client.id])).rejects.toSatisfy(hasCode('FA528'));
    await expect(direct(support, 'UPDATE user_role SET deleted_at = now() WHERE user_id = $1', [client.id])).rejects.toSatisfy(hasCode('FA528'));
    // Outro usuário do cliente, sim.
    const other = await asUser(support, (c) => c.query(
      "INSERT INTO user_account (economic_group_id, name, email) VALUES ($1, 'BALCONISTA', $2) RETURNING id", [created.groupId, `b-${tag()}@x.test`]), { commit: true });
    await run(support, 'SELECT app.set_temporary_password($1, $2, $3)', [other.rows[0].id, 'x', '']);

    for (const table of ['central_nfe', 'fiscal_document', 'fiscal_event', 'fiscal_number_void', 'nfe_correction', 'nfce_resend_request']) {
      const attempt = async (user) => {
        const c = await ownerPool.connect();
        try {
          await c.query('BEGIN');
          await c.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
          return await c.query(`INSERT INTO ${table} DEFAULT VALUES`).then(() => null, (error) => error);
        } finally {
          await c.query('ROLLBACK');
          c.release();
        }
      };
      expect(hasCode('FA529')(await attempt(support)), table).toBe(true);
      expect(hasCode('FA529')(await attempt(client)), table).toBe(false);
    }

    for (const [user, sql, params] of [
      [client, 'UPDATE user_account SET name = $2 WHERE id = $1', [support.id, 'Outro nome']],
      [client, 'UPDATE user_role SET deleted_at = now() WHERE user_id = $1', [support.id]],
      [client, "INSERT INTO user_account (economic_group_id, name, platform_user_id) VALUES ($1, 'Falso', $2)", [created.groupId, client.id]],
      [client, 'UPDATE user_account SET platform_user_id = $1 WHERE id = $2', [client.id, other.rows[0].id]],
    ]) {
      await expect(direct(user, sql, params)).rejects.toSatisfy(hasCode('FA527'));
    }
    await expect(ownerPool.query("INSERT INTO user_credential (user_id, password_hash, must_change_password) VALUES ($1, 'x', false)", [support.id])).rejects.toSatisfy(hasCode('FA527'));
    // Deixando a plataforma, o acesso acaba na hora.
    await ownerPool.query('UPDATE platform_admin SET deleted_at = now() WHERE user_id = $1', [platform.id]);
    try {
      expect((await validate(hash)).userId).toBe(platform.id);
    } finally {
      await ownerPool.query('UPDATE platform_admin SET deleted_at = NULL WHERE user_id = $1', [platform.id]);
    }
  });

  it('senha temporária nova do administrador do cliente', async () => {
    const data = tenantData();
    const created = await createTenant(platform, data);
    const theirs = await session({ id: created.adminId });
    const reset = (user, group, hash = 'hash-novo') => asUser(user, (c) =>
      c.query('SELECT app.reset_tenant_admin_password($1, $2, $3) AS e', [group, hash, '']).then((r) => r.rows[0].e), { commit: true });
    await expect(reset(b.admin, created.groupId)).rejects.toSatisfy(hasCode('FA002'));
    await expect(reset(platform, a.group.id)).rejects.toSatisfy(hasCode('FA525'));
    await expect(reset(platform, created.branchId)).rejects.toSatisfy(hasCode('FA524'));
    await expect(reset(platform, created.groupId, ' ')).rejects.toSatisfy(hasCode('FA005'));
    expect(await reset(platform, created.groupId)).toBe(data.admin.email);
    expect((await ownerPool.query('SELECT password_hash, must_change_password FROM user_credential WHERE user_id = $1', [created.adminId])).rows)
      .toEqual([{ password_hash: 'hash-novo', must_change_password: true }]);
    expect(await validate(theirs)).toBeNull();
  });
});
