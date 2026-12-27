import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

// Despesas: tipos, lançamento com parcelas e rateio, despesa que nasce paga, cancelamento, a
// ligação com o contas a pagar e os resumos por tipo e por filial.

let a;
let b;
let today;
let month;
let supplier;
let otherGroupSupplier;
let types;
let clerk;
let viewer2;

const tag = () => randomBytes(4).toString('hex');
const dayOffset = (n) => {
  const date = new Date(`${today}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() + n);
  return date.toISOString().slice(0, 10);
};
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const typeId = (name) => types.find((t) => t.name === name).id;
const data = (changes = {}) => ({
  branch: a.branch1.id, type: typeId('ALUGUEL'), supplier: supplier.id, description: 'Aluguel da loja', document: 'REC-10',
  competence: month, amount: 3000, installments: [{ dueDate: dayOffset(10), amount: 3000 }], ...changes,
});
const create = (client, changes) =>
  client.query('SELECT app.create_expense($1::jsonb) AS id', [JSON.stringify(data(changes))]).then((r) => r.rows[0].id);
// O mês da lista é o do vencimento; sem outro, o do vencimento padrão dos testes.
const monthOf = (n) => dayOffset(n).slice(0, 7);
const list = (client, filters = {}) => client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month: monthOf(10), ...filters })]).then((r) => r.rows[0].x);
const payables = (client, filters = {}) => client.query('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)]).then((r) => r.rows[0].x);
const titles = (client, id) =>
  client.query('SELECT * FROM purchase_payable WHERE expense_id = $1 ORDER BY line', [id]).then((r) => r.rows);
// Roda agora as conferências do fim da transação (os testes desfazem tudo, sem COMMIT).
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
const newSupplier = async (group, name) =>
  (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *', [group.id, branchCnpj(randomRoot(), 1), name])).rows[0];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  month = today.slice(0, 7);
  supplier = await newSupplier(a.group, 'IMOBILIARIA DO TESTE LTDA');
  otherGroupSupplier = await newSupplier(b.group, 'FORNECEDOR DE OUTRO GRUPO LTDA');
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
  // Lança despesas na filial 1, sem dar baixa.
  clerk = await userWith('Lançador', ['expenses.view', 'expenses.manage'], a.branch1);
  // Só vê as despesas da filial 2.
  viewer2 = await userWith('Consulta', ['expenses.view'], a.branch2);
});
afterAll(closePools);

describe('tipos de despesa', () => {
  it('o grupo nasce com a lista inicial e o Gerente com as permissões', async () => {
    expect(types.map((t) => t.name).sort((x, y) => x.localeCompare(y, 'pt'))).toEqual([
      'ÁGUA', 'ALUGUEL', 'CONTADOR', 'ENERGIA', 'FRETE', 'IMPOSTOS E TAXAS', 'INTERNET E TELEFONE', 'MANUTENÇÃO', 'MARKETING',
      'MATERIAL DE USO', 'OUTRAS', 'SALÁRIOS E ENCARGOS']);
    const { rows } = await ownerPool.query(
      `SELECT p.code FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
        WHERE rp.role_id = $1 AND rp.deleted_at IS NULL AND p.code LIKE 'expenses.%' ORDER BY p.code`, [a.managerRole.id]);
    expect(rows.map((r) => r.code)).toEqual(['expenses.configure', 'expenses.manage', 'expenses.view']);
  });

  it('cria, renomeia e desativa; nome repetido e sem permissão são recusados', async () => {
    await asUser(a.admin.id, async (client) => {
      const save = (id, d) => client.query('SELECT app.save_expense_type($1, $2::jsonb) AS id', [id, JSON.stringify(d)]).then((r) => r.rows[0].id);
      const id = await save(null, { name: '  Seguro   da loja ' });
      expect((await client.query('SELECT name, is_active FROM expense_type WHERE id = $1', [id])).rows[0]).toEqual({ name: 'SEGURO DA LOJA', is_active: true });
      await expectCode(client, () => save(null, { name: 'ALUGUEL' }), 'FA270');
      await expectCode(client, () => save(id, { name: 'energia' }), 'FA270');
      await expectCode(client, () => save(null, { name: '' }), 'FA271');
      await expectCode(client, () => save(null, { name: 'x'.repeat(61) }), 'FA271');
      await expectCode(client, () => save(id, { name: 'Seguro', isActive: 'não' }), 'FA271');
      await save(id, { name: 'Seguro', isActive: false });
      expect((await client.query('SELECT name, is_active FROM expense_type WHERE id = $1', [id])).rows[0]).toEqual({ name: 'SEGURO', is_active: false });
      // Tipo desativado não recebe despesa nova.
      await expectCode(client, () => create(client, { type: id }), 'FA265');
      const options = (await client.query('SELECT app.expense_options() AS x')).rows[0].x;
      expect(options.can_configure).toBe(true);
      expect(options.types.find((t) => t.id === id)).toMatchObject({ name: 'SEGURO', is_active: false, expenses: 0 });
      expect(options.suppliers.map((s) => s.id)).toEqual([supplier.id]);
      expect(options.branches.map((x) => x.id).sort()).toEqual([a.branch1.id, a.branch2.id, a.branchFree.id].sort());
    });
    await asUser(clerk.id, async (client) => {
      await expectCode(client, () => client.query('SELECT app.save_expense_type(NULL, $1::jsonb)', [JSON.stringify({ name: 'Novo' })]), 'FA002');
      const options = (await client.query('SELECT app.expense_options() AS x')).rows[0].x;
      expect(options.can_configure).toBe(false);
      expect(options.branches.find((x) => x.id === a.branch1.id)).toMatchObject({ can_manage: true, can_pay: false, can_view: true });
      expect(options.branches.find((x) => x.id === a.branch2.id)).toMatchObject({ can_manage: false, can_view: false });
    });
    // Tipo de outro grupo não é alterado.
    await asUser(b.admin.id, async (client) => {
      await expectCode(client, () => client.query('SELECT app.save_expense_type($1, $2::jsonb)', [typeId('ALUGUEL'), JSON.stringify({ name: 'Outro' })]), 'FA006');
    });
    await asUser(a.noBranchUser.id, async (client) => {
      await expectCode(client, () => client.query('SELECT app.expense_options()'), 'FA002');
    });
  });
});

describe('lançamento', () => {
  it('uma parcela, sem rateio: um título em aberto e 100% na filial que paga', async () => {
    await asUser(clerk.id, async (client) => {
      const id = await create(client);
      await immediate(client);
      const [title] = await titles(client, id);
      expect(title).toMatchObject({ branch_id: a.branch1.id, invoice_id: null, confirmation_id: null, supplier_id: supplier.id, line: 1,
        number: 'REC-10', amount: '3000.00', status: 'open', paid_principal: '0.00' });
      expect((await client.query('SELECT branch_id, percent, amount FROM expense_allocation WHERE expense_id = $1', [id])).rows)
        .toEqual([{ branch_id: a.branch1.id, percent: '100.00', amount: '3000.00' }]);
      expect((await ownerQueryKinds(client, id))).toEqual(['created']);
      const result = await list(client);
      expect(result.month).toBe(monthOf(10));
      const row = result.rows.find((r) => r.id === id);
      expect(row).toMatchObject({ type_name: 'ALUGUEL', supplier_name: 'IMOBILIARIA DO TESTE LTDA', amount: 3000, paid: 0, balance: 3000,
        status: 'open', next_due: dayOffset(10), overdue: false, can_manage: true, document_number: 'REC-10', competence: `${month}-01` });
      expect(row.titles).toHaveLength(1);
      expect(row.allocations).toEqual([{ branch_id: a.branch1.id, branch_name: a.branch1.name, percent: 100, amount: 3000 }]);
      // No contas a pagar, com a origem.
      const payable = (await payables(client)).rows.find((r) => r.id === title.id);
      expect(payable).toMatchObject({ expense_id: id, expense_type: 'ALUGUEL', expense_description: 'ALUGUEL DA LOJA', invoice_id: null,
        invoice_number: null, supplier_name: 'IMOBILIARIA DO TESTE LTDA', amount: 3000, balance: 3000, can_pay: false });
    });
  });

  it('várias parcelas viram títulos; a soma diferente do valor é recusada', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { amount: 1000, document: null, installments: [
        { dueDate: dayOffset(-3), amount: 400, number: 'A-1' }, { dueDate: dayOffset(30), amount: 350.5 }, { dueDate: dayOffset(60), amount: 249.5 }] });
      await immediate(client);
      expect((await titles(client, id)).map((t) => [t.line, t.number, t.amount])).toEqual([[1, 'A-1', '400.00'], [2, null, '350.50'], [3, null, '249.50']]);
      const row = (await list(client, { month: monthOf(-3) })).rows.find((r) => r.id === id);
      expect(row).toMatchObject({ status: 'open', overdue: true, next_due: dayOffset(-3) });
      await expectCode(client, () => create(client, { amount: 1000, installments: [{ dueDate: dayOffset(1), amount: 999.99 }] }), 'FA267');
    });
  });

  it('dados inválidos são recusados', async () => {
    await asUser(a.admin.id, async (client) => {
      for (const changes of [
        { amount: 0 }, { amount: 10.001 }, { amount: 'abc' }, { competence: '2026-13' }, { competence: '26-01' }, { competence: '2090-01' },
        { type: null }, { type: a.branch1.id }, { supplier: null }, { supplier: otherGroupSupplier.id }, { description: 'x'.repeat(201) },
        { installments: [] }, { installments: null }, { installments: [{ dueDate: '10/01/2026', amount: 3000 }] },
        { installments: [{ dueDate: dayOffset(1), amount: -1 }] }, { installments: [{ dueDate: '1990-01-01', amount: 3000 }] },
        { allocations: [{ branch: b.branch1.id, percent: 100 }] }, { allocations: [{ branch: a.branch1.id, percent: 0 }] },
        { allocations: [{ branch: a.branch1.id, percent: 50 }, { branch: a.branch1.id, percent: 50 }] },
        { allocations: [{ branch: a.branch1.id, percent: 33.333 }] }, { allocations: 'tudo' }, { paid: 'sim' },
      ]) {
        await expectCode(client, () => create(client, changes), 'FA265');
      }
      await expectCode(client, () => create(client, { allocations: [{ branch: a.branch1.id, percent: 60 }, { branch: a.branch2.id, percent: 30 }] }), 'FA266');
    });
  });

  it('só lança quem tem expenses.manage na filial que paga', async () => {
    await asUser(clerk.id, (client) => expectCode(client, () => create(client, { branch: a.branch2.id }), 'FA002'));
    await asUser(viewer2.id, (client) => expectCode(client, () => create(client, { branch: a.branch2.id }), 'FA002'));
    await asUser(b.admin.id, (client) => expectCode(client, () => create(client), 'FA002'));
  });
});

const ownerQueryKinds = (client, id) =>
  client.query('SELECT kind FROM expense_event WHERE expense_id = $1 ORDER BY created_at, id', [id]).then((r) => r.rows.map((x) => x.kind));

describe('rateio', () => {
  it('divide o custo pelo percentual e a última filial fica com a sobra', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { amount: 100, installments: [{ dueDate: dayOffset(5), amount: 100 }], allocations: [
        { branch: a.branch1.id, percent: 33.33 }, { branch: a.branch2.id, percent: 33.33 }, { branch: a.branchFree.id, percent: 33.34 }] });
      await immediate(client);
      const rows = (await client.query('SELECT branch_id, amount FROM expense_allocation WHERE expense_id = $1', [id])).rows;
      expect(Object.fromEntries(rows.map((r) => [r.branch_id, r.amount]))).toEqual({
        [a.branch1.id]: '33.33', [a.branch2.id]: '33.33', [a.branchFree.id]: '33.34' });
      // O título fica inteiro na filial que paga.
      expect((await titles(client, id)).map((t) => [t.branch_id, t.amount])).toEqual([[a.branch1.id, '100.00']]);
    });
  });

  it('o resumo por filial usa o rateio e respeita as filiais que a pessoa vê', async () => {
    await asUser(a.admin.id, async (client) => {
      const base = await list(client);
      const shared = await create(client, { type: typeId('ENERGIA'), amount: 1000, installments: [{ dueDate: dayOffset(10), amount: 1000 }],
        allocations: [{ branch: a.branch1.id, percent: 70 }, { branch: a.branch2.id, percent: 30 }] });
      const own = await create(client, { amount: 500, installments: [{ dueDate: dayOffset(10), amount: 500 }] });
      const all = await list(client);
      expect(all.total - base.total).toBe(1500);
      const branchAmount = (result, branch) => result.by_branch.find((x) => x.branch_id === branch.id)?.amount ?? 0;
      const typeAmount = (result, name) => result.by_type.find((x) => x.name === name)?.amount ?? 0;
      expect(branchAmount(all, a.branch1) - branchAmount(base, a.branch1)).toBe(1200);
      expect(branchAmount(all, a.branch2) - branchAmount(base, a.branch2)).toBe(300);
      expect(typeAmount(all, 'ENERGIA') - typeAmount(base, 'ENERGIA')).toBe(1000);
      expect(typeAmount(all, 'ALUGUEL') - typeAmount(base, 'ALUGUEL')).toBe(500);
      // Filtro pela filial 2: só a despesa rateada, com a parte dela.
      const second = await list(client, { branch: a.branch2.id });
      expect(second.rows.map((r) => r.id)).toContain(shared);
      expect(second.rows.map((r) => r.id)).not.toContain(own);
      expect(second.by_branch.map((x) => x.branch_id)).toEqual([a.branch2.id]);
      expect(typeAmount(second, 'ENERGIA') - typeAmount(await list(client, { branch: a.branch2.id, type: typeId('ALUGUEL') }), 'ENERGIA')).toBeGreaterThanOrEqual(300);
      expect((await list(client, { type: typeId('ENERGIA') })).rows.map((r) => r.id)).toContain(shared);
      expect((await list(client, { type: typeId('ENERGIA') })).rows.map((r) => r.id)).not.toContain(own);
      expect((await list(client, { supplier: a.branch1.id })).rows).toEqual([]);
      expect((await list(client, { month: '2020-01' })).rows).toEqual([]);
      await expectCode(client, () => list(client, { month: '2020-1' }), 'FA005');
      await expectCode(client, () => list(client, { status: 'x' }), 'FA005');

      // Quem só vê a filial 2 enxerga a despesa rateada e só a parte da filial 2 nos totais.
      await client.query("SELECT set_config('app.user_id', $1, true)", [viewer2.id]);
      const seen = await list(client);
      expect(seen.rows.map((r) => r.id)).toContain(shared);
      expect(seen.rows.map((r) => r.id)).not.toContain(own);
      expect(seen.by_branch.map((x) => x.branch_id)).toEqual([a.branch2.id]);
      expect(seen.rows.find((r) => r.id === shared).can_manage).toBe(false);
    });
    await asUser(a.noBranchUser.id, (client) => expectCode(client, () => list(client), 'FA002'));
  });

  it('o banco recusa rateio ou parcelas que não fecham, mesmo fora das funções', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const id = (await client.query(
        `INSERT INTO expense (economic_group_id, branch_id, type_id, supplier_id, competence, amount)
         VALUES ($1, $2, $3, $4, $5, 100) RETURNING id`, [a.group.id, a.branch1.id, typeId('OUTRAS'), supplier.id, `${month}-01`])).rows[0].id;
      await client.query('INSERT INTO expense_allocation (economic_group_id, expense_id, branch_id, percent, amount) VALUES ($1, $2, $3, 90, 90)', [a.group.id, id, a.branch1.id]);
      await client.query('SAVEPOINT s');
      await expect(client.query('SET CONSTRAINTS ALL IMMEDIATE')).rejects.toSatisfy(hasCode('FA266'));
      await client.query('ROLLBACK TO s');
      await client.query('INSERT INTO expense_allocation (economic_group_id, expense_id, branch_id, percent, amount) VALUES ($1, $2, $3, 10, 10)', [a.group.id, id, a.branch2.id]);
      await client.query('SAVEPOINT s');
      await expect(client.query('SET CONSTRAINTS ALL IMMEDIATE')).rejects.toSatisfy(hasCode('FA267'));
      await client.query('ROLLBACK TO s');
      // Título sem origem ou com as duas.
      await client.query('SAVEPOINT s');
      await expect(client.query(
        `INSERT INTO purchase_payable (economic_group_id, branch_id, supplier_id, line, due_date, amount) VALUES ($1, $2, $3, 1, $4, 100)`,
        [a.group.id, a.branch1.id, supplier.id, today])).rejects.toSatisfy(hasCode('FA265'));
      await client.query('ROLLBACK TO s');
      await client.query('INSERT INTO purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, due_date, amount) VALUES ($1, $2, $3, $4, 1, $5, 100)',
        [a.group.id, a.branch1.id, id, supplier.id, today]);
      await client.query('SET CONSTRAINTS ALL IMMEDIATE');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('despesa que nasce paga', () => {
  it('as parcelas entram baixadas, com a data e a forma', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { amount: 200, installments: [{ dueDate: dayOffset(-2), amount: 120 }, { dueDate: dayOffset(-1), amount: 80 }],
        paid: { paidOn: dayOffset(-1), method: 'pix' } });
      await immediate(client);
      const rows = await titles(client, id);
      expect(rows.map((t) => [t.status, t.paid_principal])).toEqual([['paid', '120.00'], ['paid', '80.00']]);
      const payments = (await client.query(
        'SELECT x.paid_on::text, x.principal, x.method, x.paid_by FROM purchase_payable_payment x JOIN purchase_payable p ON p.id = x.payable_id WHERE p.expense_id = $1 ORDER BY p.line', [id])).rows;
      expect(payments).toEqual([
        { paid_on: dayOffset(-1), principal: '120.00', method: 'pix', paid_by: a.admin.id },
        { paid_on: dayOffset(-1), principal: '80.00', method: 'pix', paid_by: a.admin.id }]);
      expect((await list(client, { month: monthOf(-1) })).rows.find((r) => r.id === id)).toMatchObject({ status: 'paid', paid: 200, balance: 0, next_due: null, overdue: false });
      expect((await list(client, { month: monthOf(-1), status: 'paid' })).rows.map((r) => r.id)).toContain(id);
      expect((await list(client, { month: monthOf(-1), status: 'open' })).rows.map((r) => r.id)).not.toContain(id);
      // Data no futuro ou forma desconhecida: a regra é a da baixa.
      await expectCode(client, () => create(client, { paid: { paidOn: dayOffset(1), method: 'pix' } }), 'FA659');
      await expectCode(client, () => create(client, { paid: { paidOn: today, method: 'fiado' } }), 'FA659');
    });
  });

  it('exige payables.pay', async () => {
    await asUser(clerk.id, (client) => expectCode(client, () => create(client, { paid: { paidOn: today, method: 'cash' } }), 'FA002'));
  });
});

describe('cancelamento', () => {
  it('sem parcela paga: os títulos saem do contas a pagar e a despesa fica cancelada', async () => {
    await asUser(clerk.id, async (client) => {
      const id = await create(client);
      const [title] = await titles(client, id);
      const cancel = (reason) => client.query('SELECT app.cancel_expense($1, $2)', [id, reason]);
      await expectCode(client, () => cancel('  '), 'FA302');
      await cancel('Lançada em duplicidade');
      await immediate(client);
      expect((await client.query('SELECT status, cancel_reason, cancelled_by FROM expense WHERE id = $1', [id])).rows[0])
        .toEqual({ status: 'cancelled', cancel_reason: 'LANÇADA EM DUPLICIDADE', cancelled_by: clerk.id });
      expect((await titles(client, id))[0].deleted_at).not.toBeNull();
      expect((await payables(client, { status: 'all' })).rows.map((r) => r.id)).not.toContain(title.id);
      expect(await ownerQueryKinds(client, id)).toEqual(['created', 'cancelled']);
      // Sai da lista padrão e dos totais; aparece em "canceladas".
      expect((await list(client)).rows.map((r) => r.id)).not.toContain(id);
      const cancelled = await list(client, { status: 'cancelled' });
      expect(cancelled.rows.find((r) => r.id === id)).toMatchObject({ status: 'cancelled', balance: 0, cancel_reason: 'LANÇADA EM DUPLICIDADE' });
      expect(cancelled.total).toBe(0);
      await expectCode(client, () => cancel('De novo, por engano'), 'FA269');
    });
  });

  it('com parcela paga é recusado; estornada a baixa, cancela', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { amount: 300, installments: [{ dueDate: dayOffset(1), amount: 100 }, { dueDate: dayOffset(31), amount: 200 }] });
      const [first] = await titles(client, id);
      const payment = (await client.query('SELECT app.pay_payable($1, $2::jsonb) AS id', [first.id, JSON.stringify({ paidOn: today, principal: 40, method: 'boleto' })])).rows[0].id;
      expect((await list(client, { month: monthOf(1) })).rows.find((r) => r.id === id)).toMatchObject({ status: 'partial', paid: 40, balance: 260 });
      await expectCode(client, () => client.query('SELECT app.cancel_expense($1, $2)', [id, 'Não era desta loja']), 'FA268');
      await client.query('SELECT app.reverse_payable_payment($1, $2)', [payment, 'Baixa no título errado']);
      await client.query('SELECT app.cancel_expense($1, $2)', [id, 'Não era desta loja']);
      await immediate(client);
      expect((await client.query('SELECT status FROM expense WHERE id = $1', [id])).rows[0].status).toBe('cancelled');
    });
  });

  it('só cancela quem tem expenses.manage na filial que paga, no próprio grupo', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { branch: a.branch2.id });
      await client.query("SELECT set_config('app.user_id', $1, true)", [clerk.id]);
      await expectCode(client, () => client.query('SELECT app.cancel_expense($1, $2)', [id, 'Sem permissão aqui']), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => client.query('SELECT app.cancel_expense($1, $2)', [id, 'Outro grupo']), 'FA006');
    });
  });
});

describe('mês do vencimento', () => {
  // Meses longe dos outros testes: os totais são só destas despesas.
  const months = { first: '2041-01', second: '2041-02', third: '2041-03' };
  const parcelled = (client) => create(client, {
    competence: null, amount: 100, installments: [{ dueDate: '2041-01-31', amount: 33.33 }, { dueDate: '2041-02-28', amount: 33.33 }, { dueDate: '2041-03-31', amount: 33.34 }],
    allocations: [{ branch: a.branch1.id, percent: 50 }, { branch: a.branch2.id, percent: 50 }] });

  it('a parcelada conta em cada mês com a parcela que vence nele; a soma dos meses é o valor da despesa', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await parcelled(client);
      await immediate(client);
      // Sem competência, fica o mês do primeiro vencimento.
      expect((await client.query('SELECT competence::text FROM expense WHERE id = $1', [id])).rows[0].competence).toBe('2041-01-01');
      const results = [];
      for (const value of Object.values(months)) results.push(await list(client, { month: value }));
      expect(results.map((r) => r.total)).toEqual([33.33, 33.33, 33.34]);
      expect(results.map((r) => r.rows.map((x) => [x.id, x.month_amount, x.month_due_date, x.amount, x.month_status]))).toEqual([
        [[id, 33.33, '2041-01-31', 100, 'open']], [[id, 33.33, '2041-02-28', 100, 'open']], [[id, 33.34, '2041-03-31', 100, 'open']]]);
      // O rateio de cada mês fecha a parcela, com a sobra na última filial.
      const parts = results.map((r) => Object.fromEntries(r.by_branch.map((x) => [x.branch_id, x.amount])));
      for (const [i, part] of parts.entries()) expect(part[a.branch1.id] + part[a.branch2.id]).toBeCloseTo(results[i].total, 2);
      expect(results[0].by_type).toEqual([{ type_id: typeId('ALUGUEL'), name: 'ALUGUEL', amount: 33.33 }]);
      expect((await list(client, { month: '2041-04' })).rows).toEqual([]);
    });
  });

  it('a situação e o saldo são os da parcela do mês; mudar o vencimento muda o mês', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await parcelled(client);
      const [first, second] = await titles(client, id);
      await client.query('SELECT app.pay_payable($1, $2::jsonb)', [first.id, JSON.stringify({ paidOn: today, principal: 33.33, method: 'pix' })]);
      const at = async (value, status) => (await list(client, { month: value, ...(status ? { status } : {}) })).rows;
      expect(await at(months.first, 'paid')).toMatchObject([{ id, status: 'partial', month_status: 'paid', month_paid: 33.33, month_balance: 0 }]);
      expect(await at(months.first, 'open')).toEqual([]);
      expect(await at(months.second, 'open')).toMatchObject([{ id, month_status: 'open', month_balance: 33.33 }]);
      await client.query('SELECT app.edit_payable($1, $2::jsonb)', [second.id, JSON.stringify({ dueDate: '2041-03-05' })]);
      expect(await at(months.second)).toEqual([]);
      expect(await at(months.third)).toMatchObject([{ id, month_amount: 66.67, month_due_date: '2041-03-05' }]);
    });
  });

  it('a competência informada não muda o mês da lista, e a cancelada aparece no mês do vencimento', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { competence: '2040-12', amount: 80, installments: [{ dueDate: '2041-01-10', amount: 80 }] });
      expect((await list(client, { month: '2040-12' })).rows).toEqual([]);
      expect((await list(client, { month: months.first })).rows).toMatchObject([{ id, competence: '2040-12-01' }]);
      await client.query('SELECT app.cancel_expense($1, $2)', [id, 'Lançada errada']);
      expect((await list(client, { month: months.first })).rows).toEqual([]);
      const cancelled = await list(client, { month: months.first, status: 'cancelled' });
      expect(cancelled.rows).toMatchObject([{ id, month_status: 'cancelled', month_amount: 80, month_balance: 0 }]);
      expect(cancelled.total).toBe(0);
    });
  });
});

describe('contas a pagar e painel', () => {
  it('quem vê as despesas da filial vê os títulos delas; a baixa continua em payables.pay', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      const [title] = await titles(client, id);
      await client.query("SELECT set_config('app.user_id', $1, true)", [clerk.id]);
      expect((await payables(client)).rows.map((r) => r.id)).toContain(title.id);
      await expectCode(client, () => client.query('SELECT app.pay_payable($1, $2::jsonb)', [title.id, JSON.stringify({ paidOn: today, principal: 10, method: 'pix' })]), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [viewer2.id]);
      expect((await payables(client)).rows.map((r) => r.id)).not.toContain(title.id);
    });
  });

  it('os títulos das despesas entram no financeiro do painel', async () => {
    await asUser(a.admin.id, async (client) => {
      const finance = () => client.query('SELECT app.dashboard_finance($1::date, $2::date, $3::jsonb) AS x', [dayOffset(-30), today, '{}']).then((r) => r.rows[0].x);
      const before = await finance();
      await create(client, { amount: 750, installments: [{ dueDate: dayOffset(3), amount: 750 }] });
      const after = await finance();
      expect(after.payables.open - before.payables.open).toBe(750);
    });
  });

  it('o custo por filial fica na view, sem as canceladas', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { amount: 100, installments: [{ dueDate: dayOffset(5), amount: 100 }],
        allocations: [{ branch: a.branch1.id, percent: 25 }, { branch: a.branch2.id, percent: 75 }] });
      const cost = () => client.query('SELECT branch_id, amount FROM v_expense_cost WHERE expense_id = $1 ORDER BY amount', [id]).then((r) => r.rows);
      expect(await cost()).toEqual([{ branch_id: a.branch1.id, amount: '25.00' }, { branch_id: a.branch2.id, amount: '75.00' }]);
      await client.query('SELECT app.cancel_expense($1, $2)', [id, 'Lançada errada']);
      expect(await cost()).toEqual([]);
    });
  });
});
