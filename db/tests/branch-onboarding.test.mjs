import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

// Implantação de filiais: a despesa obrigatória, a situação por filial e a dispensa com motivo.

let a;
let b;
let month;
let supplier;
let types;
let clerk;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const typeId = (name) => types.find((t) => t.name === name).id;
const shift = (ym, delta) => {
  const index = Number(ym.slice(0, 4)) * 12 + Number(ym.slice(5, 7)) - 1 + delta;
  return `${Math.floor(index / 12)}-${String((index % 12) + 1).padStart(2, '0')}`;
};
const schedule = (client, changes = {}, id = null) =>
  client.query('SELECT app.save_expense_schedule($1, $2::jsonb) AS id', [id, JSON.stringify({
    type: typeId('ALUGUEL'), branch: a.branch1.id, supplier: supplier.id, dueDay: 10, amount: 3000, amountKind: 'fixed', allocations: [],
    startsOn: month, endsOn: null, ...changes,
  })]).then((r) => r.rows[0].id);
const saveType = (client, name, changes) =>
  client.query('SELECT app.save_expense_type($1, $2::jsonb)', [typeId(name), JSON.stringify({ name, ...changes })]);
const exempt = (client, reason, branch = a.branch1.id, type = typeId('ALUGUEL')) =>
  client.query('SELECT app.set_expense_exemption($1, $2, $3)', [branch, type, reason]);
const onboarding = (client) => client.query('SELECT app.branch_onboarding() AS x').then((r) => r.rows[0].x);
/** A situação do aluguel na filial. */
const rent = async (client, branch = a.branch1.id) =>
  (await onboarding(client)).branches.find((x) => x.id === branch).expenses.find((x) => x.type_id === typeId('ALUGUEL'));
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
/** Como administrador, com o aluguel já obrigatório; tudo é desfeito no fim. */
const withRent = (run) => asUser(a.admin.id, async (client) => {
  await saveType(client, 'ALUGUEL', { isRequired: true });
  await run(client);
});

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  month = (await ownerPool.query("SELECT to_char(now() AT TIME ZONE 'America/Sao_Paulo', 'YYYY-MM') AS m")).rows[0].m;
  supplier = (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *',
    [a.group.id, branchCnpj(randomRoot(), 1), 'IMOBILIARIA IMPLANTACAO LTDA'])).rows[0];
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
  // Configura despesas só na filial 1.
  clerk = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Configurador ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Configurador ${tag()}`])).rows[0];
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'expenses.configure'", [role.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [clerk.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [clerk.id, role.id, a.branch1.id]);
});
afterAll(closePools);

describe('tipo obrigatório', () => {
  it('nenhum tipo nasce obrigatório; renomear e desativar não mexem na marca', async () => {
    await asUser(a.admin.id, async (client) => {
      expect((await onboarding(client)).branches.every((x) => x.expenses.length === 0)).toBe(true);
      await saveType(client, 'ALUGUEL', { isRequired: true });
      await saveType(client, 'ALUGUEL', { isActive: true });
      const options = (await client.query('SELECT app.expense_options() AS x')).rows[0].x;
      expect(options.types.find((t) => t.name === 'ALUGUEL').is_required).toBe(true);
      expect(options.types.find((t) => t.name === 'ENERGIA').is_required).toBe(false);
      await expectCode(client, () => saveType(client, 'ALUGUEL', { isRequired: 'sim' }), 'FA271');
      // O tipo desativado deixa de ser exigido: não daria para cadastrar.
      await saveType(client, 'ALUGUEL', { isActive: false });
      expect((await onboarding(client)).branches.every((x) => x.expenses.length === 0)).toBe(true);
    });
  });
});

describe('situação', () => {
  it('cada pessoa vê só as filiais em que configura despesas', async () => {
    await withRent(async (client) => {
      expect((await onboarding(client)).branches.map((x) => x.id).sort()).toEqual([a.branch1.id, a.branch2.id, a.branchFree.id].sort());
      await asPerson(client, clerk);
      const own = await onboarding(client);
      expect(own.month).toBe(month);
      expect(own.branches.map((x) => x.id)).toEqual([a.branch1.id]);
      // Outro grupo não enxerga nem a exigência.
      await asPerson(client, b.admin);
      expect((await onboarding(client)).branches.every((x) => x.expenses.length === 0)).toBe(true);
      await asPerson(client, a.noBranchUser);
      await expectCode(client, () => onboarding(client), 'FA002');
    });
  });

  it('falta, começa depois, vigente, desativada e vencida', async () => {
    await withRent(async (client) => {
      expect(await rent(client)).toMatchObject({ status: 'missing', cause: 'never', paid_by: null, reason: null });
      const id = await schedule(client, { startsOn: shift(month, 1) });
      expect(await rent(client)).toMatchObject({ status: 'missing', cause: 'future', starts_on: shift(month, 1) });
      await schedule(client, {}, id);
      expect(await rent(client)).toMatchObject({ status: 'current', cause: null, ends_on: null, paid_by: null });
      expect(await rent(client, a.branch2.id)).toMatchObject({ status: 'missing', cause: 'never' });
      await schedule(client, { isActive: false }, id);
      expect(await rent(client)).toMatchObject({ status: 'missing', cause: 'inactive' });
      await schedule(client, { startsOn: shift(month, -5), endsOn: shift(month, -1) }, id);
      expect(await rent(client)).toMatchObject({ status: 'missing', cause: 'expired', ends_on: shift(month, -1) });
    });
  });

  it('vence em breve quando termina neste mês ou no próximo, menos com a renovação já cadastrada', async () => {
    await withRent(async (client) => {
      const id = await schedule(client, { endsOn: month });
      expect(await rent(client)).toMatchObject({ status: 'ending', ends_on: month });
      await schedule(client, { endsOn: shift(month, 1) }, id);
      expect(await rent(client)).toMatchObject({ status: 'ending', ends_on: shift(month, 1) });
      await schedule(client, { endsOn: shift(month, 2) }, id);
      expect(await rent(client)).toMatchObject({ status: 'current' });
      await schedule(client, { endsOn: month }, id);
      await schedule(client, { startsOn: shift(month, 1) });
      expect(await rent(client)).toMatchObject({ status: 'current' });
    });
  });

  it('o rateio decide a filial coberta', async () => {
    await withRent(async (client) => {
      await schedule(client, { branch: a.branch2.id, allocations: [{ branch: a.branch1.id, percent: 60 }, { branch: a.branchFree.id, percent: 40 }] });
      expect(await rent(client)).toMatchObject({ status: 'current', paid_by: a.branch2.name });
      // A que paga, fora do rateio, não fica com o custo.
      expect(await rent(client, a.branch2.id)).toMatchObject({ status: 'missing' });
      // Quem só configura a filial 1 recebe a situação, sem fornecedor nem valor.
      await asPerson(client, clerk);
      expect(Object.keys(await rent(client)).sort()).toEqual(['cause', 'ends_on', 'paid_by', 'reason', 'starts_on', 'status', 'type_id', 'type_name']);
    });
  });
});

describe('dispensa', () => {
  it('com motivo, some da pendência; desfeita, volta a faltar', async () => {
    await withRent(async (client) => {
      await exempt(client, '  Imóvel próprio ');
      const row = await rent(client);
      expect(row).toMatchObject({ status: 'exempt', cause: null });
      expect(row.reason.toLowerCase()).toBe('imóvel próprio');
      expect(await rent(client, a.branch2.id)).toMatchObject({ status: 'missing' });
      await exempt(client, 'Outro motivo');
      expect((await client.query('SELECT count(*)::int AS n FROM v_expense_exemption')).rows[0].n).toBe(1);
      await exempt(client, null);
      expect(await rent(client)).toMatchObject({ status: 'missing' });
    });
  });

  it('recusa sem motivo, tipo não exigido, filial de fora e despesa vigente', async () => {
    await withRent(async (client) => {
      await expectCode(client, () => exempt(client, '  '), 'FA302');
      await expectCode(client, () => exempt(client, 'x'.repeat(201)), 'FA302');
      await expectCode(client, () => exempt(client, 'Motivo', a.branch1.id, typeId('ENERGIA')), 'FA006');
      await expectCode(client, () => exempt(client, 'Motivo', b.branch1.id), 'FA002');
      await schedule(client);
      await expectCode(client, () => exempt(client, 'Motivo'), 'FA397');
      await asPerson(client, clerk);
      await expectCode(client, () => exempt(client, 'Motivo', a.branch2.id), 'FA002');
    });
  });

  it('a programação que passa a valer desfaz a dispensa: desativada depois, volta a faltar', async () => {
    await withRent(async (client) => {
      await exempt(client, 'Imóvel próprio');
      // A que só começa depois não mexe na dispensa.
      const id = await schedule(client, { startsOn: shift(month, 1) });
      expect(await rent(client)).toMatchObject({ status: 'exempt' });
      await schedule(client, {}, id);
      expect(await rent(client)).toMatchObject({ status: 'current' });
      await schedule(client, { isActive: false }, id);
      expect(await rent(client)).toMatchObject({ status: 'missing', cause: 'inactive' });
    });
  });
});
