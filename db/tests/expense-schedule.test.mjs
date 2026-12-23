import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

// Despesas programadas: a programação por tipo, a geração mensal pela rotina e o ajuste do valor.

let a;
let b;
let today;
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
const typeId = (name) => types.find((t) => t.name === name.toUpperCase()).id;
const shift = (ym, delta) => {
  const index = Number(ym.slice(0, 4)) * 12 + Number(ym.slice(5, 7)) - 1 + delta;
  return `${Math.floor(index / 12)}-${String((index % 12) + 1).padStart(2, '0')}`;
};
const schedule = (changes = {}) => ({
  type: typeId('Aluguel'), branch: a.branch1.id, supplier: supplier.id, description: 'Aluguel da loja', dueDay: 10, amount: 3000,
  amountKind: 'fixed', allocations: [], startsOn: month, endsOn: null, ...changes,
});
const save = (client, changes, id = null) =>
  client.query('SELECT app.save_expense_schedule($1, $2::jsonb) AS id', [id, JSON.stringify(schedule(changes))]).then((r) => r.rows[0].id);
const asWorker = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'expenses', true)");
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [user.id]);
const generate = (client, day = today) => client.query('SELECT app.generate_scheduled_expenses($1::date) AS n', [day]).then((r) => r.rows[0].n);
/** Roda a rotina e volta para o administrador (sem usuário, a RLS não mostra nada). */
const run = async (client, day = today) => {
  await asWorker(client);
  const count = await generate(client, day);
  await asPerson(client, a.admin);
  return count;
};
const generated = (client, id) =>
  client.query("SELECT e.*, to_char(e.competence, 'YYYY-MM') AS ym FROM expense e WHERE e.schedule_id = $1 ORDER BY e.competence", [id]).then((r) => r.rows);
const title = (client, expenseId) =>
  client.query('SELECT *, due_date::text AS due FROM purchase_payable WHERE expense_id = $1 AND deleted_at IS NULL', [expenseId]).then((r) => r.rows);
const immediate = async (client) => {
  await client.query('SET CONSTRAINTS ALL IMMEDIATE');
  await client.query('SET CONSTRAINTS ALL DEFERRED');
};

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
  // Dia 5 do mês atual: o vencimento no dia 10 ainda não passou e o do mês seguinte fica a mais de 35 dias.
  today = (await ownerPool.query("SELECT to_char(date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo') + interval '4 days', 'YYYY-MM-DD') AS d")).rows[0].d;
  month = today.slice(0, 7);
  supplier = (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *',
    [a.group.id, branchCnpj(randomRoot(), 1), 'IMOBILIARIA PROGRAMADA LTDA'])).rows[0];
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
  clerk = await userWith('Lançador', ['expenses.view', 'expenses.manage'], a.branch1);
});
afterAll(closePools);

describe('programação', () => {
  it('cria, lista e altera; só quem configura despesas na filial', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await save(client, { allocations: [{ branch: a.branch1.id, percent: '70' }, { branch: a.branch2.id, percent: 30 }], endsOn: shift(month, 11) });
      let [row] = (await client.query('SELECT app.expense_schedules() AS x')).rows[0].x;
      expect(row).toMatchObject({ id, type_name: 'ALUGUEL', branch_id: a.branch1.id, supplier_name: 'IMOBILIARIA PROGRAMADA LTDA', due_day: 10,
        amount: 3000, amount_kind: 'fixed', starts_on: month, ends_on: shift(month, 11), is_active: true, last_competence: null });
      expect(row.allocations).toEqual([
        { branch_id: a.branch1.id, branch_name: a.branch1.name, percent: 70 }, { branch_id: a.branch2.id, branch_name: a.branch2.name, percent: 30 }]);
      await save(client, { amount: 3200.5, amountKind: 'variable', dueDay: 31, isActive: false }, id);
      [row] = (await client.query('SELECT app.expense_schedules() AS x')).rows[0].x;
      expect(row).toMatchObject({ amount: 3200.5, amount_kind: 'variable', due_day: 31, is_active: false, ends_on: null, allocations: [] });
      await asPerson(client, clerk);
      await expectCode(client, () => save(client), 'FA002');
      await expectCode(client, () => save(client, {}, id), 'FA002');
      await expectCode(client, () => client.query('SELECT app.expense_schedules()'), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => save(client, {}, id), 'FA006');
    });
  });

  it('recusa dados inválidos', async () => {
    await asUser(a.admin.id, async (client) => {
      for (const changes of [
        { dueDay: 0 }, { dueDay: 32 }, { dueDay: 'dez' }, { amount: 0 }, { amount: 1.999 }, { amountKind: 'às vezes' }, { startsOn: '2026-13' },
        { startsOn: null }, { endsOn: shift(month, -1) }, { endsOn: 'nunca' }, { type: null }, { type: a.branch1.id }, { supplier: a.branch1.id },
        { description: 'x'.repeat(201) },
      ]) {
        await expectCode(client, () => save(client, changes), 'FA272');
      }
      await expectCode(client, () => save(client, { allocations: [{ branch: b.branch1.id, percent: 100 }] }), 'FA265');
      await expectCode(client, () => save(client, { allocations: 'tudo' }), 'FA265');
      await expectCode(client, () => save(client, { allocations: [{ branch: a.branch1.id, percent: 40 }] }), 'FA266');
      await expectCode(client, () => save(client, { branch: b.branch1.id }), 'FA002');
    });
  });
});

describe('lançamento ao salvar', () => {
  const program = (client, changes, id = null) =>
    client.query('SELECT app.program_expense($1, $2::jsonb) AS x', [id, JSON.stringify(schedule(changes))]).then((r) => r.rows[0].x);

  it('lança o mês atual na hora, e a rotina não repete', async () => {
    await asUser(a.admin.id, async (client) => {
      const saved = await program(client, { amountKind: 'variable' });
      await immediate(client);
      expect(saved.due_dates[0]).toBe(`${month}-10`);
      const rows = await generated(client, saved.id);
      expect(rows).toHaveLength(saved.due_dates.length);
      expect(rows[0]).toMatchObject({ ym: month, amount_pending: true, branch_id: a.branch1.id });
      const [row] = await title(client, rows[0].id);
      expect(row).toMatchObject({ due: `${month}-10`, amount: '3000.00' });
      const now = (await client.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
      await run(client, now);
      expect(await generated(client, saved.id)).toHaveLength(rows.length);
      // Alterar não muda nem repete o que já foi lançado.
      expect((await program(client, { amount: 3500 }, saved.id)).due_dates).toEqual([]);
      expect((await generated(client, saved.id))[0].amount).toBe('3000.00');
    });
  });

  it('desativada ou que começa depois não lança; ativada, lança', async () => {
    await asUser(a.admin.id, async (client) => {
      const off = await program(client, { isActive: false });
      expect(off.due_dates).toEqual([]);
      expect((await program(client, { startsOn: shift(month, 3) })).due_dates).toEqual([]);
      expect((await program(client, {}, off.id)).due_dates[0]).toBe(`${month}-10`);
    });
  });

  it('segue a permissão de quem salva, e a geração de uma só não é liberada', async () => {
    await asUser(clerk.id, async (client) => {
      await expectCode(client, () => program(client), 'FA002');
      await expect(client.query('SELECT app.generate_schedule_expenses(NULL::expense_schedule, CURRENT_DATE)')).rejects.toMatchObject({ code: '42501' });
    });
  });
});

describe('geração mensal', () => {
  it('gera a despesa do mês com o título e o rateio, uma vez só', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await save(client, { allocations: [{ branch: a.branch1.id, percent: 70 }, { branch: a.branch2.id, percent: 30 }] });
      expect(await run(client)).toBeGreaterThanOrEqual(1);
      await immediate(client);
      const rows = await generated(client, id);
      expect(rows.map((r) => [r.ym, r.amount, r.amount_pending, r.status, r.created_by])).toEqual([[month, '3000.00', false, 'active', null]]);
      const [payable] = await title(client, rows[0].id);
      expect(payable).toMatchObject({ branch_id: a.branch1.id, supplier_id: supplier.id, line: 1, due: `${month}-10`, amount: '3000.00', status: 'open' });
      expect((await client.query('SELECT branch_id, amount FROM expense_allocation WHERE expense_id = $1 ORDER BY amount', [rows[0].id])).rows)
        .toEqual([{ branch_id: a.branch2.id, amount: '900.00' }, { branch_id: a.branch1.id, amount: '2100.00' }]);
      expect((await client.query('SELECT kind, user_id FROM expense_event WHERE expense_id = $1', [rows[0].id])).rows).toEqual([{ kind: 'generated', user_id: null }]);
      // Rodar de novo no mesmo dia não duplica.
      await run(client);
      expect(await generated(client, id)).toHaveLength(1);
      // Perto do vencimento do mês seguinte (a até 35 dias), gera a próxima.
      await run(client, `${month}-20`);
      expect((await generated(client, id)).map((r) => r.ym)).toEqual([month, shift(month, 1)]);
      const [row] = (await client.query('SELECT app.expense_schedules() AS x')).rows[0].x.filter((s) => s.id === id);
      expect(row.last_competence).toBe(shift(month, 1));
      const listed = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month })])).rows[0].x.rows.find((r) => r.id === rows[0].id);
      expect(listed).toMatchObject({ scheduled: true, amount_pending: false, can_adjust: true, status: 'open', created_by_name: null });
    });
  });

  it('respeita a vigência, a programação desativada e o tipo desativado; cancelada não volta', async () => {
    await asUser(a.admin.id, async (client) => {
      const future = await save(client, { startsOn: shift(month, 2) });
      const ended = await save(client, { startsOn: shift(month, -6), endsOn: shift(month, -1) });
      const off = await save(client, { isActive: false });
      const insurance = (await client.query('SELECT app.save_expense_type(NULL, $1::jsonb) AS id', [JSON.stringify({ name: `Seguro ${tag()}` })])).rows[0].id;
      const typeOff = await save(client, { type: insurance });
      await client.query('SELECT app.save_expense_type($1, $2::jsonb)', [insurance, JSON.stringify({ name: `Seguro ${tag()}`, isActive: false })]);
      const lastDay = await save(client, { dueDay: 31 });
      const live = await save(client);
      await run(client);
      for (const id of [future, ended, off, typeOff]) expect(await generated(client, id)).toEqual([]);
      // Dia 31 em mês mais curto vence no último dia do mês.
      const [last] = await generated(client, lastDay);
      const end = (await client.query("SELECT (($1 || '-01')::date + interval '1 month' - interval '1 day')::date::text AS d", [month])).rows[0].d;
      expect((await title(client, last.id))[0].due).toBe(end);
      const [expense] = await generated(client, live);
      await client.query('SELECT app.cancel_expense($1, $2)', [expense.id, 'Mês sem aluguel']);
      await run(client);
      expect((await generated(client, live)).map((r) => r.status)).toEqual(['cancelled']);
    });
  });

  it('só a rotina gera', async () => {
    await asUser(a.admin.id, (client) => expectCode(client, () => generate(client), 'FA002'));
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'abc', true)");
      await expectCode(client, () => generate(client), 'FA002');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('valor a confirmar', () => {
  it('a despesa variável nasce estimada; o ajuste muda a despesa, o rateio e o título', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await save(client, { type: typeId('Energia'), amountKind: 'variable', amount: 800,
        allocations: [{ branch: a.branch1.id, percent: 33.33 }, { branch: a.branch2.id, percent: 33.33 }, { branch: a.branchFree.id, percent: 33.34 }] });
      await run(client);
      const [expense] = await generated(client, id);
      expect(expense.amount_pending).toBe(true);
      const [before] = await title(client, expense.id);
      await asPerson(client, clerk);
      const adjust = (data, target = expense.id) => client.query('SELECT app.confirm_expense_amount($1, $2::jsonb)', [target, JSON.stringify(data)]);
      const listed = async () => (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month })])).rows[0].x.rows.find((r) => r.id === expense.id);
      expect(await listed()).toMatchObject({ amount_pending: true, can_adjust: true, amount: 800 });
      for (const data of [{ amount: 0 }, { amount: 'x' }, { amount: 10.555 }, { amount: 100, dueDate: '10/01/2026' }, { amount: 100, dueDate: '1990-01-01' }, {}]) {
        await expectCode(client, () => adjust(data), 'FA265');
      }
      await adjust({ amount: 912.35, dueDate: `${month}-15` });
      await immediate(client);
      expect(await listed()).toMatchObject({ amount_pending: false, amount: 912.35, balance: 912.35, next_due: `${month}-15` });
      const [after] = await title(client, expense.id);
      expect(after).toMatchObject({ amount: '912.35', due: `${month}-15`, line: 1, status: 'open' });
      expect(after.id).not.toBe(before.id);
      expect((await client.query('SELECT deleted_at FROM purchase_payable WHERE id = $1', [before.id])).rows[0].deleted_at).not.toBeNull();
      // O lançador só enxerga a parte da própria filial: o rateio inteiro é conferido como administrador.
      await asPerson(client, a.admin);
      const parts = (await client.query('SELECT amount FROM expense_allocation WHERE expense_id = $1 ORDER BY created_at, id', [expense.id])).rows.map((r) => r.amount);
      expect(parts).toEqual(['304.09', '304.09', '304.17']);
      expect((await client.query('SELECT kind FROM expense_event WHERE expense_id = $1 ORDER BY created_at, id', [expense.id])).rows.map((r) => r.kind))
        .toEqual(['generated', 'adjusted']);
      await asPerson(client, clerk);
      // Confirmar o mesmo valor só tira a marca; ajustar de novo continua valendo sem baixa.
      await adjust({ amount: 912.35 });
      expect((await title(client, expense.id))[0].id).toBe(after.id);
      await adjust({ amount: 900 });
      await immediate(client);

      // Com baixa, não ajusta; cancelada, também não.
      await asPerson(client, a.admin);
      const [current] = await title(client, expense.id);
      const payment = (await client.query('SELECT app.pay_payable($1, $2::jsonb) AS id', [current.id, JSON.stringify({ paidOn: (await client.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d, principal: 100, method: 'pix' })])).rows[0].id;
      await expectCode(client, () => adjust({ amount: 950 }), 'FA273');
      await client.query('SELECT app.reverse_payable_payment($1, $2)', [payment, 'Baixa no título errado']);
      await client.query('SELECT app.cancel_expense($1, $2)', [expense.id, 'Conta em duplicidade']);
      await expectCode(client, () => adjust({ amount: 950 }), 'FA273');
    });
  });

  it('despesa lançada à mão não tem ajuste; outro grupo e quem não lança são recusados', async () => {
    await asUser(a.admin.id, async (client) => {
      const manual = (await client.query('SELECT app.create_expense($1::jsonb) AS id', [JSON.stringify({
        branch: a.branch2.id, type: typeId('Outras'), supplier: supplier.id, competence: month, amount: 50, installments: [{ dueDate: `${month}-20`, amount: 50 }] })])).rows[0].id;
      const adjust = (data) => client.query('SELECT app.confirm_expense_amount($1, $2::jsonb)', [manual, JSON.stringify(data)]);
      await expectCode(client, () => adjust({ amount: 60 }), 'FA273');
      const listed = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month })])).rows[0].x.rows.find((r) => r.id === manual);
      expect(listed).toMatchObject({ scheduled: false, amount_pending: false, can_adjust: false });
      await asPerson(client, clerk);
      await expectCode(client, () => adjust({ amount: 60 }), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => adjust({ amount: 60 }), 'FA006');
    });
  });
});
