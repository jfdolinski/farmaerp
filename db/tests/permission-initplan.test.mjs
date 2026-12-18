import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setUser } from './helpers.mjs';

// Regras de acesso sem conferência linha a linha (0166): app.permitted_branch_ids devolve, de uma vez,
// as filiais em que o usuário tem a permissão. Precisa dar sempre o mesmo resultado de
// app.has_permission(código, filial), que era chamada para cada linha.

let a;
let b;
let users;
let branches;
let codes;

async function asUser(userId, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, userId);
    return (await client.query(sql, params)).rows;
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const insertUser = async (name) =>
    (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
  const role = (user, roleRow, branch = null) =>
    ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, roleRow.id, branch?.id ?? null]);
  const link = (user, branch) => ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);

  // Gerente só da filial 1, mas com acesso às filiais 1 e 2.
  const managerOne = await insertUser('Gerente da filial 1');
  // O vínculo com a filial vem antes do perfil preso a ela (o banco exige).
  await link(managerOne, a.branch1);
  await link(managerOne, a.branch2);
  await role(managerOne, a.managerRole, a.branch1);
  // Gerente da rede (perfil sem filial), com acesso a uma filial só.
  const managerAll = await insertUser('Gerente da rede');
  await role(managerAll, a.managerRole);
  await link(managerAll, a.branch2);
  // Dois perfis: consulta na rede e gerente só na filial 2.
  const mixed = await insertUser('Consulta e gerente');
  await link(mixed, a.branch1);
  await link(mixed, a.branch2);
  await role(mixed, a.viewer);
  await role(mixed, a.managerRole, a.branch2);
  // Perfil preso a uma filial de que o usuário perdeu o acesso depois.
  const orphan = await insertUser('Perfil sem acesso');
  await link(orphan, a.branch1);
  await link(orphan, a.branchFree);
  await role(orphan, a.managerRole, a.branchFree);
  await ownerPool.query('UPDATE user_branch SET deleted_at = now() WHERE user_id = $1 AND branch_id = $2', [orphan.id, a.branchFree.id]);
  // Desativado e excluído: administradores que não podem nada.
  // O perfil é dado com o usuário ativo (o banco exige); a situação muda depois.
  const inactive = await insertUser('Administrador desativado');
  await role(inactive, a.adminRole);
  await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [inactive.id]);
  const deleted = await insertUser('Administrador excluído');
  await role(deleted, a.adminRole);
  await ownerPool.query('UPDATE user_account SET deleted_at = now() WHERE id = $1', [deleted.id]);

  users = [
    a.admin, a.secondAdmin, a.oneBranchUser, a.twoBranchesUser, a.noBranchUser, b.admin, b.oneBranchUser,
    managerOne, managerAll, mixed, orphan, inactive, deleted,
  ];
  branches = [a.branch1, a.branch2, a.branchFree, b.branch1, b.branch2, b.branchFree].map((branch) => branch.id);
  codes = (await ownerPool.query('SELECT code FROM permission WHERE deleted_at IS NULL ORDER BY code')).rows.map((row) => row.code);
});

afterAll(closePools);

describe('app.permitted_branch_ids', () => {
  it('dá o mesmo resultado de app.has_permission para todo usuário, permissão e filial', async () => {
    expect(codes.length).toBeGreaterThan(30);
    let compared = 0;
    let granted = 0;
    for (const user of users) {
      const rows = await asUser(
        user.id,
        `SELECT c.code, br.id AS branch_id,
                app.has_permission(c.code, br.id) AS one_by_one,
                br.id = ANY ((SELECT app.permitted_branch_ids(c.code))::uuid[]) AS all_at_once
           FROM unnest($1::text[]) AS c(code) CROSS JOIN unnest($2::uuid[]) AS br(id)`,
        [codes, branches],
      );
      const different = rows.filter((row) => row.one_by_one !== row.all_at_once);
      expect(different, `usuário ${user.name}`).toEqual([]);
      compared += rows.length;
      granted += rows.filter((row) => row.one_by_one).length;
    }
    expect(compared).toBe(users.length * codes.length * branches.length);
    // O teste só vale se houver casos dos dois lados.
    expect(granted).toBeGreaterThan(100);
    expect(granted).toBeLessThan(compared);
  });

  it('casos conhecidos: perfil preso a uma filial, perfil da rede, acesso por filial e outro grupo', async () => {
    const permitted = async (user, code) => (await asUser(user.id, 'SELECT app.permitted_branch_ids($1) AS ids', [code]))[0].ids.sort();
    const named = (name) => users.find((user) => user.name === name.toUpperCase());
    const sorted = (...list) => list.map((branch) => branch.id).sort();
    // Administrador: todas as filiais do grupo dele, nenhuma do outro.
    expect(await permitted(a.admin, 'sales.view')).toEqual(sorted(a.branch1, a.branch2, a.branchFree));
    expect(await permitted(b.admin, 'sales.view')).toEqual(sorted(b.branch1, b.branch2, b.branchFree));
    // Consulta: só terminals.view, só nas filiais a que tem acesso.
    expect(await permitted(a.oneBranchUser, 'terminals.view')).toEqual(sorted(a.branch1));
    expect(await permitted(a.twoBranchesUser, 'terminals.view')).toEqual(sorted(a.branch1, a.branch2));
    expect(await permitted(a.oneBranchUser, 'sales.view')).toEqual([]);
    expect(await permitted(a.noBranchUser, 'terminals.view')).toEqual([]);
    // Gerente só da filial 1: a filial 2, a que ele tem acesso, não entra.
    expect(await permitted(named('Gerente da filial 1'), 'sales.view')).toEqual(sorted(a.branch1));
    // Gerente da rede com acesso a uma filial: só ela.
    expect(await permitted(named('Gerente da rede'), 'sales.view')).toEqual(sorted(a.branch2));
    // Consulta na rede e gerente só na filial 2.
    expect(await permitted(named('Consulta e gerente'), 'terminals.view')).toEqual(sorted(a.branch1, a.branch2));
    expect(await permitted(named('Consulta e gerente'), 'sales.view')).toEqual(sorted(a.branch2));
    // Perfil preso a uma filial sem acesso, usuário desativado e usuário excluído: nada.
    expect(await permitted(named('Perfil sem acesso'), 'sales.view')).toEqual([]);
    expect(await permitted(named('Administrador desativado'), 'sales.view')).toEqual([]);
    expect(await permitted(named('Administrador excluído'), 'sales.view')).toEqual([]);
  });

  it('sem usuário na sessão, permissão desconhecida ou vazia: nenhuma filial', async () => {
    expect((await asUser(null, 'SELECT app.permitted_branch_ids($1) AS ids', ['sales.view']))[0].ids).toEqual([]);
    // A ordem das filiais não faz parte do resultado.
    expect([...(await asUser(a.admin.id, 'SELECT app.permitted_branch_ids(NULL) AS ids'))[0].ids].sort()).toEqual(
      [...((await asUser(a.admin.id, 'SELECT array_agg(id) AS ids FROM unnest($1::uuid[]) AS t(id) WHERE app.has_permission(NULL, id)', [branches]))[0].ids ?? [])].sort(),
    );
    expect((await asUser(a.oneBranchUser.id, 'SELECT app.permitted_branch_ids($1) AS ids', ['nao.existe']))[0].ids).toEqual([]);
  });
});

describe('políticas de acesso', () => {
  it('nenhuma confere a permissão linha a linha, nem recalcula as filiais ou o grupo a cada linha', async () => {
    const { rows } = await ownerPool.query(
      `SELECT tablename, policyname, COALESCE(qual, '') || ' ' || COALESCE(with_check, '') AS text
         FROM pg_policies WHERE schemaname = 'public' ORDER BY 1, 2`,
    );
    expect(rows.length).toBeGreaterThan(200);
    const name = (row) => `${row.tablename}.${row.policyname}`;
    // app.has_permission com a filial da linha: use branch_id = ANY ((SELECT app.permitted_branch_ids('código'))::uuid[]).
    // Só passa a forma com NULL, que não depende da linha (regra sem filial).
    const perRow = rows.filter((row) => /app\.has_permission\('[a-z_.]+'::text, (?!NULL)/.test(row.text)).map(name);
    expect(perRow, 'políticas com app.has_permission(código, filial da linha)').toEqual([]);
    // Estas duas só valem dentro de (SELECT ...), que é calculado uma vez por consulta.
    const bare = (fn) => rows.filter((row) => new RegExp(`(?<!SELECT )app\\.${fn}\\(\\)`).test(row.text)).map(name);
    expect(bare('allowed_branch_ids'), 'app.allowed_branch_ids() fora de (SELECT ...)').toEqual([]);
    expect(bare('current_user_group'), 'app.current_user_group() fora de (SELECT ...)').toEqual([]);
    expect(rows.filter((row) => row.text.includes('permitted_branch_ids')).length).toBeGreaterThanOrEqual(50);
  });

  it('a lista de filiais é calculada uma vez por consulta (InitPlan), e não no filtro de cada linha', async () => {
    const plan = (await asUser(a.admin.id, 'EXPLAIN (COSTS OFF) SELECT count(*) FROM pdv_auth_event')).map((row) => row['QUERY PLAN']).join('\n');
    // A filial da linha é comparada com o resultado já calculado (e pode até usar o índice da filial).
    expect(plan).toMatch(/branch_id = ANY \(\(InitPlan \d+\)/);
    expect(plan).not.toMatch(/has_permission/);
  });
});
