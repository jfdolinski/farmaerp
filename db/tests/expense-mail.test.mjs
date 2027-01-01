import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';
import { boleto } from './payment-codes.mjs';

// Despesas: faturas que chegam por e-mail. O remetente na programação, a fatura aplicada à despesa
// (sem baixa muda; com baixa só avisa), a fatura sem despesa vinculada à mão e os anexos.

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
const asMail = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'mail', true)");
const asExpenses = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'expenses', true)");
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [user.id]);
const typeId = (name) => types.find((t) => t.name === name).id;

async function mailAccount(client, branch) {
  const { rows: [row] } = await client.query(
    `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                      encrypted_password, password_set_at, fetch_invoices, send_corrections)
     SELECT c.economic_group_id, b.id, 'loja@farmacia.test', 'smtp.farmacia.test', 587, 'imap.farmacia.test', 993, $2, now(), true, false
       FROM branch b JOIN company c ON c.id = b.company_id WHERE b.id = $1
     RETURNING *`,
    [branch.id, Buffer.alloc(40, 5)],
  );
  return row;
}
const saveSchedule = (client, changes = {}, id = null) =>
  client.query('SELECT app.save_expense_schedule($1, $2::jsonb) AS id', [id, JSON.stringify({
    type: types[0].id, branch: a.branch1.id, supplier: supplier.id, description: 'Conta de luz', dueDay: 10, amount: 500,
    amountKind: 'variable', allocations: [{ branch: a.branch1.id, percent: 60 }, { branch: a.branch2.id, percent: 40 }], startsOn: month, endsOn: null,
    senderEmail: 'Faturas@Energia.test', ...changes,
  })]).then((r) => r.rows[0].id);
/** Conta de e-mail, programação com remetente e a despesa do mês gerada. Termina como a rotina de e-mail. */
async function scene(client, changes = {}) {
  const account = await mailAccount(client, a.branch1);
  await asPerson(client, a.admin);
  const scheduleId = await saveSchedule(client, changes);
  await asExpenses(client);
  await client.query('SELECT app.generate_scheduled_expenses($1::date)', [today]);
  await asPerson(client, a.admin);
  const expense = (await client.query('SELECT * FROM expense WHERE schedule_id = $1', [scheduleId])).rows[0];
  await asMail(client);
  return { account, scheduleId, expense };
}
let uid = 0;
const receive = (client, account, invoice, sender = 'faturas@energia.test', at = `${today}T12:00:00-03:00`, fixedUid = null) => {
  uid += 1;
  return client.query('SELECT app.mail_expense_invoice($1, $2, $3, $4, $5, $6::jsonb) AS r', [
    account.id, '77', fixedUid ?? uid, at, sender, JSON.stringify(invoice)]).then((r) => r.rows[0].r);
};
const mail = (client, id) => client.query('SELECT *, due_date::text AS due, previous_due_date::text AS previous_due FROM expense_mail WHERE id = $1', [id]).then((r) => r.rows[0]);
const titles = (client, expenseId) =>
  client.query('SELECT *, due_date::text AS due FROM purchase_payable WHERE expense_id = $1 AND deleted_at IS NULL', [expenseId]).then((r) => r.rows);
const day = (n) => `${month}-${String(n).padStart(2, '0')}`;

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
  // Dia 5 do mês atual: o vencimento no dia 10 ainda não passou.
  today = (await ownerPool.query("SELECT to_char(date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo') + interval '4 days', 'YYYY-MM-DD') AS d")).rows[0].d;
  month = today.slice(0, 7);
  supplier = (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *',
    [a.group.id, branchCnpj(randomRoot(), 1), 'COMPANHIA DE ENERGIA DO TESTE'])).rows[0];
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
  clerk = await userWith('Lançador', ['expenses.view', 'expenses.manage'], a.branch1);
});
afterAll(closePools);

describe('remetente na programação', () => {
  it('guarda em minúsculas, lista e recusa endereço inválido', async () => {
    await asOwner(async (client) => {
          await asPerson(client, a.admin);
      const id = await saveSchedule(client);
      let [row] = (await client.query('SELECT app.expense_schedules() AS x')).rows[0].x;
      expect(row).toMatchObject({ id, sender_email: 'faturas@energia.test' });
      await saveSchedule(client, { senderEmail: '  ' }, id);
      [row] = (await client.query('SELECT app.expense_schedules() AS x')).rows[0].x;
      expect(row.sender_email).toBeNull();
      for (const senderEmail of ['faturas', 'a@b', 'a b@c.com', `${'x'.repeat(250)}@c.com`]) {
        await expectCode(client, () => saveSchedule(client, { senderEmail }), 'FA272');
      }
    });
  });
});

describe('fatura que chega', () => {
  it('só a rotina de e-mail registra; o remetente precisa estar numa programação da filial da caixa', async () => {
    await asOwner(async (client) => {
      const { account } = await scene(client);
      expect((await client.query('SELECT app.mail_expense_senders($1) AS s', [account.id])).rows[0].s).toEqual(['faturas@energia.test']);
      await expectCode(client, () => receive(client, account, { source: 'boleto', amount: 10 }, 'outro@energia.test'), 'FA276');
      await expectCode(client, () => receive(client, account, { source: 'fax', amount: 10 }), 'FA276');
      await asPerson(client, a.admin);
      await expectCode(client, () => receive(client, account, { source: 'boleto', amount: 10 }), 'FA002');
      await expectCode(client, () => client.query('SELECT app.mail_expense_senders($1)', [account.id]), 'FA002');
      await expectCode(client, () => client.query('SELECT app.mail_expense_file($1, $2, $3, $4, $5, $6, $7)', [account.id, 'a.pdf', 'application/pdf', 'pdf', Buffer.from('x'), 'a'.repeat(64), false]), 'FA002');
    });
  });

  it('despesa sem baixa: valor, vencimento, título, rateio e impostos mudam; a mesma mensagem não entra de novo', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      expect(expense).toMatchObject({ amount: '500.00', amount_pending: true });
      const result = await receive(client, account, {
        source: 'xml', amount: 612.35, dueDate: day(15), number: '000123',
        taxes: [{ kind: 'icms', base: 612.35, rate: 18, amount: 110.22 }, { kind: 'pis', base: null, rate: null, amount: 6.1 }],
      }, ' Faturas@Energia.TEST ', undefined, 900);
      expect(result).toMatchObject({ duplicate: false, outcome: 'updated', expense_id: expense.id });
      // De novo: nada muda.
      expect(await receive(client, account, { source: 'xml', amount: 999 }, undefined, undefined, 900)).toEqual({ id: result.id, duplicate: true });

      await asPerson(client, a.admin);
      expect(await mail(client, result.id)).toMatchObject({
        outcome: 'updated', read_source: 'xml', amount: '612.35', due: day(15), document_number: '000123', previous_amount: '500.00',
        previous_due: day(10), sender_email: 'faturas@energia.test', resolved_by: null });
      expect((await mail(client, result.id)).resolved_at).not.toBeNull();
      const now = (await client.query('SELECT * FROM expense WHERE id = $1', [expense.id])).rows[0];
      expect(now).toMatchObject({ amount: '612.35', amount_pending: false });
      expect(await titles(client, expense.id)).toMatchObject([{ amount: '612.35', due: day(15), status: 'open' }]);
      const allocations = (await client.query('SELECT branch_id, amount FROM expense_allocation WHERE expense_id = $1 AND deleted_at IS NULL ORDER BY percent DESC', [expense.id])).rows;
      expect(allocations).toEqual([{ branch_id: a.branch1.id, amount: '367.41' }, { branch_id: a.branch2.id, amount: '244.94' }]);
      const taxes = (await client.query('SELECT kind, amount, source, creditable FROM expense_tax WHERE expense_id = $1 AND deleted_at IS NULL ORDER BY kind', [expense.id])).rows;
      expect(taxes).toEqual([
        { kind: 'icms', amount: '110.22', source: 'xml', creditable: false }, { kind: 'pis', amount: '6.10', source: 'xml', creditable: false }]);
      expect((await client.query("SELECT kind FROM expense_event WHERE expense_id = $1 AND kind IN ('mail', 'taxes') ORDER BY kind", [expense.id])).rows.map((r) => r.kind))
        .toEqual(['mail', 'taxes']);

      // Na tela das despesas a fatura aparece na despesa; e nada fica pendente.
      const list = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month })])).rows[0].x;
      expect(list.rows.find((r) => r.id === expense.id).mails).toMatchObject([{ id: result.id, outcome: 'updated', amount: 612.35, previous_amount: 500, resolved: true, files: [] }]);
      const inbox = (await client.query("SELECT app.expense_mails('{}'::jsonb) AS x")).rows[0].x;
      expect(inbox).toMatchObject({ pending: 0, rows: [] });

      // Fatura corrigida depois, com o "gera crédito" já marcado: a marca continua.
      await client.query('SELECT app.set_expense_taxes($1, $2::jsonb)', [expense.id, JSON.stringify([{ kind: 'icms', amount: 110.22, creditable: true }])]);
      await asMail(client);
      expect(await receive(client, account, { source: 'xml', amount: 612.35, dueDate: day(15), taxes: [{ kind: 'icms', amount: 100 }] })).toMatchObject({ outcome: 'unchanged' });
      await asPerson(client, a.admin);
      expect((await client.query('SELECT kind, amount, source, creditable FROM expense_tax WHERE expense_id = $1 AND deleted_at IS NULL', [expense.id])).rows)
        .toEqual([{ kind: 'icms', amount: '100.00', source: 'xml', creditable: true }]);
    });
  });

  it('só o valor (conta de consumo): o vencimento continua; vencimento absurdo não vale', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      expect(await receive(client, account, { source: 'utility', amount: 480.1 })).toMatchObject({ outcome: 'updated', expense_id: expense.id });
      expect(await receive(client, account, { source: 'boleto', amount: 481, dueDate: '2031-01-01' })).toMatchObject({ outcome: 'unlinked' });
      await asPerson(client, a.admin);
      expect(await titles(client, expense.id)).toMatchObject([{ amount: '480.10', due: day(10) }]);
    });
  });

  it('o código do boleto vai para o título; o que não confere ou já está em outro título fica de fora', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      const code = boleto({ amount: 520, due: day(12), free: String(Date.now()) });
      const { id } = await receive(client, account, { source: 'boleto', amount: 520, dueDate: day(12), barcode: code.line.replace(/\D/g, '') });
      expect((await mail(client, id)).barcode).toBe(code.barcode);
      expect(await titles(client, expense.id)).toMatchObject([{ amount: '520.00', barcode: code.barcode }]);
      // Fatura corrigida, com um código que não confere: o do valor antigo sai e a fatura vale.
      const wrong = await receive(client, account, { source: 'boleto', amount: 530, dueDate: day(12), barcode: '1'.repeat(47) });
      expect(wrong.outcome).toBe('updated');
      expect((await mail(client, wrong.id)).barcode).toBeNull();
      expect(await titles(client, expense.id)).toMatchObject([{ amount: '530.00', barcode: null }]);
      // O boleto já lançado à mão em outro título não entra de novo.
      const taken = boleto({ amount: 540, due: day(12), free: String(Date.now() + 1) });
      await asPerson(client, a.admin);
      await client.query('SELECT app.create_expense($1::jsonb)', [JSON.stringify({
        branch: a.branch1.id, type: types[0].id, supplier: supplier.id, amount: 540, installments: [{ dueDate: day(12), amount: 540, barcode: taken.barcode }] })]);
      await asMail(client);
      expect(await receive(client, account, { source: 'boleto', amount: 540, dueDate: day(12), barcode: taken.barcode })).toMatchObject({ outcome: 'updated', expense_id: expense.id });
      expect(await titles(client, expense.id)).toMatchObject([{ amount: '540.00', barcode: null }]);
    });
  });

  it('despesa com baixa nunca muda: fica o aviso até alguém conferir', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      await asPerson(client, a.admin);
      const [title] = await titles(client, expense.id);
      await client.query('SELECT app.pay_payable($1, $2::jsonb)', [title.id, JSON.stringify({ paidOn: day(1), principal: 500, method: 'pix' })]);
      await asMail(client);
      const diverged = await receive(client, account, { source: 'boleto', amount: 530, dueDate: day(10), taxes: [] });
      expect(diverged).toMatchObject({ outcome: 'diverged', expense_id: expense.id });
      expect(await receive(client, account, { source: 'boleto', amount: 500, dueDate: day(10) })).toMatchObject({ outcome: 'unchanged' });

      await asPerson(client, clerk);
      expect((await client.query('SELECT amount FROM expense WHERE id = $1', [expense.id])).rows[0].amount).toBe('500.00');
      expect(await titles(client, expense.id)).toMatchObject([{ amount: '500.00', status: 'paid' }]);
      let inbox = (await client.query("SELECT app.expense_mails('{}'::jsonb) AS x")).rows[0].x;
      expect(inbox.pending).toBe(1);
      expect(inbox.rows).toMatchObject([{ id: diverged.id, outcome: 'diverged', amount: 530, resolved: false, can_manage: true, expense: { id: expense.id, amount: 500 } }]);
      await client.query('SELECT app.resolve_expense_mail($1)', [diverged.id]);
      await expectCode(client, () => client.query('SELECT app.resolve_expense_mail($1)', [diverged.id]), 'FA275');
      inbox = (await client.query("SELECT app.expense_mails('{}'::jsonb) AS x")).rows[0].x;
      expect(inbox).toMatchObject({ pending: 0, rows: [] });
      inbox = (await client.query('SELECT app.expense_mails($1::jsonb) AS x', [JSON.stringify({ status: 'all', branch: a.branch1.id })])).rows[0].x;
      expect(inbox.rows.map((r) => [r.outcome, r.resolved]).sort()).toEqual([['diverged', true], ['unchanged', true]]);
      expect(inbox.rows.find((r) => r.outcome === 'diverged').resolved_by_name).toBe(clerk.name);
    });
  });

  it('nada lido: a fatura fica na despesa, pendente de conferência', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      const result = await receive(client, account, { source: 'none' });
      expect(result).toMatchObject({ outcome: 'unread', expense_id: expense.id });
      // Valor que não serve é como nada lido.
      expect(await receive(client, account, { source: 'boleto', amount: -3 })).toMatchObject({ outcome: 'unread' });
      await asPerson(client, a.admin);
      expect((await client.query('SELECT amount, amount_pending FROM expense WHERE id = $1', [expense.id])).rows[0]).toEqual({ amount: '500.00', amount_pending: true });
      expect((await client.query("SELECT app.expense_mails('{}'::jsonb) AS x")).rows[0].x.pending).toBe(2);
    });
  });

  it('sem despesa (ou com duas programações do mesmo remetente): fica para vincular à mão', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      // Vencimento longe de qualquer despesa gerada.
      const far = await receive(client, account, { source: 'boleto', amount: 700, dueDate: day(10).replace(month, shift(month, 3)) });
      expect(far).toMatchObject({ outcome: 'unlinked', expense_id: null });
      await asPerson(client, a.admin);
      const second = await saveSchedule(client, { description: 'Outra unidade' });
      await asExpenses(client);
      await client.query('SELECT app.generate_scheduled_expenses($1::date)', [today]);
      await asMail(client);
      const doubt = await receive(client, account, { source: 'boleto', amount: 800, dueDate: day(10) });
      expect(doubt).toMatchObject({ outcome: 'unlinked' });

      await asPerson(client, clerk);
      const inbox = (await client.query("SELECT app.expense_mails('{}'::jsonb) AS x")).rows[0].x;
      expect(inbox.pending).toBe(2);
      expect(inbox.expenses.map((e) => e.id)).toContain(expense.id);
      const other = (await client.query('SELECT id FROM expense WHERE schedule_id = $1', [second])).rows[0];
      expect(await client.query('SELECT app.link_expense_mail($1, $2) AS o', [doubt.id, other.id]).then((r) => r.rows[0].o)).toBe('updated');
      await expectCode(client, () => client.query('SELECT app.link_expense_mail($1, $2)', [doubt.id, expense.id]), 'FA275');
      await expectCode(client, () => client.query('SELECT app.link_expense_mail($1, $2)', [far.id, a.branch1.id]), 'FA006');
      expect(await mail(client, doubt.id)).toMatchObject({ outcome: 'updated', expense_id: other.id, resolved_by: clerk.id, previous_amount: '500.00' });
      expect(await titles(client, other.id)).toMatchObject([{ amount: '800.00', due: day(10) }]);
      expect((await client.query('SELECT amount FROM expense WHERE id = $1', [expense.id])).rows[0].amount).toBe('500.00');
      // Quem não lança despesas na filial não vincula nem confere; outro grupo não acha.
      const viewer = await userWith('Leitor', ['expenses.view'], a.branch1);
      await asPerson(client, viewer);
      await expectCode(client, () => client.query('SELECT app.link_expense_mail($1, $2)', [far.id, expense.id]), 'FA002');
      await expectCode(client, () => client.query('SELECT app.resolve_expense_mail($1)', [far.id]), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => client.query('SELECT app.resolve_expense_mail($1)', [far.id]), 'FA006');
    });
  });
});

describe('anexos', () => {
  it('ficam guardados na fatura e só quem vê as despesas da filial abre', async () => {
    await asOwner(async (client) => {
      const { account, expense } = await scene(client);
      const result = await receive(client, account, { source: 'boleto', amount: 505, dueDate: day(10) });
      const pdf = Buffer.from('%PDF-1.4 fatura de teste');
      const sha = createHash('sha256').update(pdf).digest('hex');
      const store = (name, kind, read) => client.query('SELECT app.mail_expense_file($1, $2, $3, $4, $5, $6, $7) AS id', [
        result.id, name, 'application/pdf', kind, pdf, sha, read]).then((r) => r.rows[0].id);
      const fileId = await store('../fatura/novembro.pdf', 'pdf', true);
      await store('', 'pdf', false);
      await expectCode(client, () => store('planilha.exe', 'programa', false), 'FA276');
      await expectCode(client, () => client.query('SELECT app.mail_expense_file($1, $2, $3, $4, $5, $6, $7)', [expense.id, 'a.pdf', 'application/pdf', 'pdf', pdf, sha, false]), 'FA276');
      for (let n = 0; n < 8; n += 1) await store(`extra-${n}.pdf`, 'pdf', false);
      await expectCode(client, () => store('demais.pdf', 'pdf', false), 'FA276');

      await asPerson(client, clerk);
      const list = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month })])).rows[0].x;
      const files = list.rows.find((r) => r.id === expense.id).mails[0].files;
      expect(files).toHaveLength(10);
      expect(files.slice(0, 2)).toMatchObject([
        { id: fileId, name: '..faturanovembro.pdf', kind: 'pdf', size: pdf.length, was_read: true }, { name: 'anexo', was_read: false }]);
      const file = (await client.query('SELECT * FROM app.expense_mail_file($1)', [fileId])).rows[0];
      expect(file).toMatchObject({ file_name: '..faturanovembro.pdf', content_type: 'application/pdf', kind: 'pdf' });
      expect(Buffer.compare(file.content, pdf)).toBe(0);
      const other = await userWith('Outra filial', ['expenses.view'], a.branch2);
      await asPerson(client, other);
      await expectCode(client, () => client.query('SELECT * FROM app.expense_mail_file($1)', [fileId]), 'FA006');
      await asPerson(client, b.admin);
      await expectCode(client, () => client.query('SELECT * FROM app.expense_mail_file($1)', [fileId]), 'FA006');
    });
  });
});

function shift(ym, delta) {
  const index = Number(ym.slice(0, 4)) * 12 + Number(ym.slice(5, 7)) - 1 + delta;
  return `${Math.floor(index / 12)}-${String((index % 12) + 1).padStart(2, '0')}`;
}
