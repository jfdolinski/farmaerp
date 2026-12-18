import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

// Impostos da despesa e os créditos tributários.

let a;
let b;
let today;
let month;
let supplier;
let types;
let clerk;
let viewer2;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const typeId = (name) => types.find((t) => t.name === name.toUpperCase()).id;
const create = (client, changes = {}) =>
  client.query('SELECT app.create_expense($1::jsonb) AS id', [JSON.stringify({
    branch: a.branch1.id, type: typeId('Energia'), supplier: supplier.id, competence: month, amount: 1000,
    installments: [{ dueDate: today, amount: 1000 }], ...changes })]).then((r) => r.rows[0].id);
const setTaxes = (client, id, taxes) => client.query('SELECT app.set_expense_taxes($1, $2::jsonb)', [id, JSON.stringify(taxes)]);
const credits = (client, filters = {}) => client.query('SELECT app.expense_tax_credits($1::jsonb) AS x', [JSON.stringify(filters)]).then((r) => r.rows[0].x);
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);

async function userWith(name, codes, branch) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch.id]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  month = today.slice(0, 7);
  supplier = (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *',
    [a.group.id, branchCnpj(randomRoot(), 1), 'COMPANHIA DE ENERGIA DO TESTE'])).rows[0];
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
  clerk = await userWith('Lançador', ['expenses.view', 'expenses.manage'], a.branch1);
  viewer2 = await userWith('Consulta', ['expenses.view'], a.branch2);
});
afterAll(closePools);

describe('impostos da despesa', () => {
  it('grava, mostra na lista e troca guardando os anteriores', async () => {
    await asUser(clerk.id, async (client) => {
      const id = await create(client);
      await setTaxes(client, id, [
        { kind: 'pis', base: 1000, rate: 1.65, amount: 16.5, creditable: true },
        { kind: 'cofins', base: '1000.00', rate: '7.6', amount: '76.00', creditable: true },
        { kind: 'icms', base: 1000, rate: 18, amount: 180 },
        { kind: 'irrf', amount: 15 },
      ]);
      const row = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month })])).rows[0].x.rows.find((r) => r.id === id);
      expect(row.taxes).toEqual([
        { kind: 'cofins', base: 1000, rate: 7.6, amount: 76, creditable: true, source: 'manual' },
        { kind: 'icms', base: 1000, rate: 18, amount: 180, creditable: false, source: 'manual' },
        { kind: 'irrf', base: null, rate: null, amount: 15, creditable: false, source: 'manual' },
        { kind: 'pis', base: 1000, rate: 1.65, amount: 16.5, creditable: true, source: 'manual' },
      ]);
      await setTaxes(client, id, [{ kind: 'pis', base: 900, rate: 1.65, amount: 14.85, creditable: true }]);
      const all = (await client.query('SELECT kind, amount, deleted_at IS NULL AS live FROM expense_tax WHERE expense_id = $1 ORDER BY created_at, kind', [id])).rows;
      expect(all.filter((x) => x.live)).toEqual([{ kind: 'pis', amount: '14.85', live: true }]);
      expect(all).toHaveLength(5);
      expect((await client.query("SELECT count(*)::int AS n FROM expense_event WHERE expense_id = $1 AND kind = 'taxes'", [id])).rows[0].n).toBe(2);
      await setTaxes(client, id, []);
      expect((await client.query('SELECT count(*)::int AS n FROM expense_tax WHERE expense_id = $1 AND deleted_at IS NULL', [id])).rows[0].n).toBe(0);
    });
  });

  it('recusa dados inválidos, despesa cancelada e quem não lança', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      for (const taxes of [
        'pis', [{ kind: 'iptu', amount: 1 }], [{ kind: 'pis' }], [{ kind: 'pis', amount: -1 }], [{ kind: 'pis', amount: 1.005 }],
        [{ kind: 'pis', amount: 1000.01 }], [{ kind: 'pis', amount: 1, rate: 101 }], [{ kind: 'pis', amount: 1, base: -5 }],
        [{ kind: 'pis', amount: 1, base: 'x' }], [{ kind: 'pis', amount: 1 }, { kind: 'pis', amount: 2 }],
        [{ kind: 'irrf', amount: 1, creditable: true }], [{ kind: 'pis', amount: 1, creditable: 'sim' }],
      ]) {
        await expectCode(client, () => setTaxes(client, id, taxes), 'FA274');
      }
      await asPerson(client, viewer2);
      await expectCode(client, () => setTaxes(client, id, []), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => setTaxes(client, id, []), 'FA006');
      await asPerson(client, a.admin);
      await client.query('SELECT app.cancel_expense($1, $2)', [id, 'Lançada em duplicidade']);
      await expectCode(client, () => setTaxes(client, id, []), 'FA269');
      // Retenção marcada como crédito também é barrada pela tabela.
      await client.query('SAVEPOINT s');
      await expect(ownerPool.query(
        `INSERT INTO expense_tax (economic_group_id, branch_id, expense_id, kind, amount, creditable) VALUES ($1, $2, $3, 'iss', 1, true)`,
        [a.group.id, a.branch1.id, id])).rejects.toSatisfy(hasCode('FA274'));
      await client.query('ROLLBACK TO s');
    });
  });
});

describe('créditos tributários', () => {
  it('soma por mês, filial e imposto; sem as canceladas e só nas filiais que a pessoa vê', async () => {
    await asUser(a.admin.id, async (client) => {
      const before = await credits(client);
      const total = (result, kind, field = 'credit') => result.totals.find((t) => t.kind === kind)?.[field] ?? 0;
      const first = await create(client);
      await setTaxes(client, first, [{ kind: 'pis', base: 1000, rate: 1.65, amount: 16.5, creditable: true }, { kind: 'iss', amount: 50 }]);
      const second = await create(client, { branch: a.branch2.id });
      await setTaxes(client, second, [{ kind: 'pis', amount: 10, creditable: true }, { kind: 'icms', amount: 180 }]);
      const cancelled = await create(client);
      await setTaxes(client, cancelled, [{ kind: 'pis', amount: 99, creditable: true }]);
      await client.query('SELECT app.cancel_expense($1, $2)', [cancelled, 'Lançada em duplicidade']);

      const after = await credits(client);
      expect(after.to).toBe(month);
      expect(after.from).toBe(`${month.slice(0, 4)}-01`);
      expect(total(after, 'pis') - total(before, 'pis')).toBe(26.5);
      expect(total(after, 'iss', 'other') - total(before, 'iss', 'other')).toBe(50);
      expect(total(after, 'icms', 'other') - total(before, 'icms', 'other')).toBe(180);
      expect(total(after, 'icms')).toBe(total(before, 'icms'));
      expect(after.rows.map((r) => r.expense_id)).toEqual(expect.arrayContaining([first, second]));
      expect(after.rows.map((r) => r.expense_id)).not.toContain(cancelled);
      expect(after.rows.find((r) => r.expense_id === first && r.kind === 'pis')).toMatchObject({
        month, branch_name: a.branch1.name, type_name: 'ENERGIA', supplier_name: 'COMPANHIA DE ENERGIA DO TESTE', base: 1000, rate: 1.65,
        amount: 16.5, creditable: true, source: 'manual', expense_amount: 1000 });
      const cell = after.months.find((m) => m.month === month && m.branch_id === a.branch2.id && m.kind === 'pis');
      expect(cell.credit).toBeGreaterThanOrEqual(10);
      // Filtro por filial e por período.
      const only2 = await credits(client, { branch: a.branch2.id });
      expect(only2.rows.map((r) => r.expense_id)).toContain(second);
      expect(only2.rows.map((r) => r.expense_id)).not.toContain(first);
      expect((await credits(client, { from: '2020-01', to: '2020-12' })).rows).toEqual([]);
      for (const filters of [{ from: '2026-1' }, { to: 'x' }, { from: '2026-05', to: '2026-01' }, { from: '2010-01', to: '2026-01' }, { branch: 'x' }]) {
        await expectCode(client, () => credits(client, filters), 'FA005');
      }
      // Quem só vê a filial 2.
      await asPerson(client, viewer2);
      const seen = await credits(client);
      expect(seen.rows.map((r) => r.expense_id)).toContain(second);
      expect(seen.rows.map((r) => r.expense_id)).not.toContain(first);
      expect((await client.query('SELECT count(*)::int AS n FROM v_expense_tax_credit WHERE expense_id = $1', [first])).rows[0].n).toBe(0);
    });
    await asUser(a.noBranchUser.id, (client) => expectCode(client, () => credits(client), 'FA002'));
  });
});
