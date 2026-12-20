import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser, submitFullCount } from './helpers.mjs';

// Contas a pagar (0297): mesclar boletos de nota de compra num boleto novo (e desfazer) e dividir um
// título em partes, com a permissão payables.edit; os originais continuam ligados às notas.

let a;
let b;
let today;
let product;
let supplier;
let types;
let payer;
let viewer;
let clerk;
let editor;
// Cada emitente vira um fornecedor do grupo na importação da nota.
const emitterA = branchCnpj(randomRoot(), 1);
const emitterB = branchCnpj(randomRoot(), 1);

const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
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

/** Nota de R$ 100 na conferência; devolve o id. */
async function reviewInvoice(client, emitter = branchCnpj(randomRoot(), 1)) {
  const number = randomInt(1, 999_999_999);
  const xml = `<nfeProc>ajustes ${tag()}</nfeProc>`;
  const id = (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
    accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DOS AJUSTES LTDA', state: 'SP' },
    totals: { products: '100.00', invoice: '100.00' },
    items: [{ number: 1, supplierCode: `A${tag()}`, barcode: product.barcode, description: 'ITEM DOS AJUSTES', ncm: '30049099', cfop: '6102', unit: 'UN',
              quantity: '10.0000', unitPrice: '10', productsValue: '100.00', batches: [] }],
  }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
  await submitFullCount(client, id);
  return id;
}
const confirm = (client, id, titles) => client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [id, JSON.stringify(titles)]);
const titlesOf = (client, column, id) =>
  client.query(`SELECT * FROM purchase_payable WHERE ${column} = $1 AND deleted_at IS NULL ORDER BY line`, [id]).then((r) => r.rows);
const pay = (client, id, data) => client.query('SELECT app.pay_payable($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const adjust = (client, id, data) => client.query('SELECT app.set_payable_adjustments($1, $2::jsonb) AS x', [id, JSON.stringify(data)]).then((r) => r.rows[0].x);
const edit = (client, id, data) => client.query('SELECT app.edit_payable($1, $2::jsonb) AS x', [id, JSON.stringify(data)]).then((r) => r.rows[0].x);
const merge = (client, ids, data = {}) => client.query('SELECT app.merge_payables($1, $2::jsonb) AS id', [ids, JSON.stringify(data)]).then((r) => r.rows[0].id);
const unmerge = (client, id) => client.query('SELECT app.unmerge_payable($1) AS n', [id]).then((r) => r.rows[0].n);
const split = (client, id, parts) => client.query('SELECT app.split_payable($1, $2::jsonb) AS ids', [id, JSON.stringify(parts)]).then((r) => r.rows[0].ids);
const remove = (client, ids, reason) => client.query('SELECT app.delete_payables($1, $2) AS x', [ids, reason]).then((r) => r.rows[0].x);
const rowOf = (client, id) => client.query('SELECT * FROM purchase_payable WHERE id = $1', [id]).then((r) => r.rows[0]);
const payMany = (client, ids, data) => client.query('SELECT app.pay_payables($1, $2::jsonb) AS x', [ids, JSON.stringify(data)]).then((r) => r.rows[0].x);
const list = (client, filters = {}) => client.query('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)]).then((r) => r.rows[0].x);
const typeId = (name) => types.find((t) => t.name === name).id;
const createExpense = (client, changes = {}) => client.query('SELECT app.create_expense($1::jsonb) AS id', [JSON.stringify({
  branch: a.branch1.id, type: typeId('ENERGIA'), supplier: supplier.id, competence: today.slice(0, 7), amount: 300,
  installments: [{ dueDate: dayOffset(5), amount: 300 }], ...changes,
})]).then((r) => r.rows[0].id);
// Roda agora as conferências do fim da transação (os testes desfazem tudo, sem COMMIT).
const immediate = async (client) => {
  await client.query('SET CONSTRAINTS ALL IMMEDIATE');
  await client.query('SET CONSTRAINTS ALL DEFERRED');
};

async function userWith(name, codes) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  const barcode = gtin();
  const conn = await appPool.connect();
  try {
    await conn.query('BEGIN');
    await setUser(conn, a.admin.id);
    product = { id: (await conn.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ajustes ${tag()}`, barcode })])).rows[0].id, barcode };
    await conn.query('COMMIT');
  } finally {
    conn.release();
  }
  supplier = (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *',
    [a.group.id, branchCnpj(randomRoot(), 1), 'ENERGIA DOS AJUSTES LTDA'])).rows[0];
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
  payer = await userWith('Baixa', ['payables.pay']);
  viewer = await userWith('Só vê compras', ['purchases.view']);
  clerk = await userWith('Lança despesa', ['expenses.view', 'expenses.manage']);
  editor = await userWith('Edita títulos', ['payables.edit']);
});
afterAll(closePools);

/** Nota com os títulos dados; devolve os títulos. */
async function invoiceTitles(client, titles) {
  const id = await reviewInvoice(client);
  await confirm(client, id, titles);
  return titlesOf(client, 'invoice_id', id);
}

/** Títulos de uma nota nova de R$ 100 do emitente dado. */
async function titleOf(client, emitter, titles = [{ due_date: dayOffset(10), amount: 100 }]) {
  const id = await reviewInvoice(client, emitter);
  await confirm(client, id, titles);
  return titlesOf(client, 'invoice_id', id);
}

describe('mesclar boletos', () => {
  it('soma os títulos num boleto novo; os originais saem da lista e continuam ligados às notas', async () => {
    await asUser(a.admin.id, async (client) => {
      const [one] = await titleOf(client, emitterA, [{ due_date: dayOffset(10), amount: 100, discount: 5 }]);
      const [two] = await titleOf(client, emitterA, [{ due_date: dayOffset(4), amount: 100, bank_fee: 2 }]);
      expect(one.supplier_id).toBe(two.supplier_id);
      const id = await merge(client, [one.id, two.id], { number: ' bol-único ' });
      const merged = await rowOf(client, id);
      expect(merged).toMatchObject({
        is_merge: true, invoice_id: null, confirmation_id: null, expense_id: null, supplier_id: one.supplier_id, branch_id: a.branch1.id,
        number: 'BOL-ÚNICO', due_date: expect.anything(), amount: '200.00', discount: '5.00', bank_fee: '2.00', amount_due: '197.00', status: 'open',
      });
      // Os originais: excluídos logicamente, apontando para o novo, cada um na sua nota.
      for (const original of [one, two]) {
        const row = await rowOf(client, original.id);
        expect(row.deleted_at).not.toBeNull();
        expect(row).toMatchObject({ merged_into_id: id, invoice_id: original.invoice_id, confirmation_id: original.confirmation_id, removed_by: a.admin.id });
      }
      const rows = (await list(client, { status: 'all', origin: 'invoice' })).rows;
      expect(rows.some((r) => r.id === one.id || r.id === two.id)).toBe(false);
      const row = rows.find((r) => r.id === id);
      // O vencimento padrão é o menor.
      expect(row).toMatchObject({ is_merge: true, due_date: dayOffset(4), amount: 200, balance: 197, supplier_name: 'DISTRIBUIDORA DOS AJUSTES LTDA',
                                  can_unmerge: true, can_split: false, can_delete: false, can_merge: true });
      expect(row.merged_from.map((m) => [m.id, m.invoice_id, m.amount])).toEqual([[two.id, two.invoice_id, 100], [one.id, one.invoice_id, 100]]);
      expect(row.merged_from[0].invoice_number).toEqual(expect.any(Number));
      // A nota continua mostrando o título dela, com o boleto em que entrou.
      const ofNote = (await client.query('SELECT app.purchase_payable($1) AS x', [one.invoice_id])).rows[0].x.confirmed.titles;
      expect(ofNote).toHaveLength(1);
      expect(ofNote[0]).toMatchObject({ line: one.line, amount: 100, status: 'open', merged_into: { number: 'BOL-ÚNICO', amount_due: 197, status: 'open' } });
      // Não aparece como despesa.
      expect((await list(client, { status: 'all', origin: 'expense' })).rows.some((r) => r.id === id)).toBe(false);
      // Mescla não se divide, não se exclui nem muda de valor: desfaz-se.
      await expectCode(client, () => edit(client, id, { amount: 150, reason: 'Boleto veio diferente' }), 'FA386');
      await expectCode(client, () => split(client, id, [{ amount: 100, dueDate: dayOffset(5) }, { amount: 100, dueDate: dayOffset(6) }]), 'FA386');
      expect(await remove(client, [id], 'Tentativa de excluir')).toEqual({ deleted: 0, total: 0, failed: [{ id, code: 'FA386' }] });
      // Dá baixa normalmente.
      await pay(client, id, { paidOn: today, principal: 197, method: 'boleto' });
      expect(await rowOf(client, id)).toMatchObject({ status: 'paid' });
      // Com baixa, não desfaz mais.
      await expectCode(client, () => unmerge(client, id), 'FA383');
    });
  });

  it('desfazer a mescla devolve os originais como eram; mescla de mescla também', async () => {
    await asUser(a.admin.id, async (client) => {
      const [one] = await titleOf(client, emitterA);
      const [two] = await titleOf(client, emitterA);
      const [three] = await titleOf(client, emitterA);
      const first = await merge(client, [one.id, two.id], { dueDate: dayOffset(30) });
      expect(await rowOf(client, first)).toMatchObject({ amount: '200.00' });
      const second = await merge(client, [first, three.id]);
      expect(await rowOf(client, second)).toMatchObject({ amount: '300.00', is_merge: true });
      expect((await rowOf(client, first)).merged_into_id).toBe(second);
      // Desfaz a de fora: volta a primeira mescla e o terceiro título.
      expect(await unmerge(client, second)).toBe(2);
      expect((await rowOf(client, second)).deleted_at).not.toBeNull();
      expect(await rowOf(client, first)).toMatchObject({ deleted_at: null, merged_into_id: null, removal_reason: null, removed_by: null });
      expect(await rowOf(client, three.id)).toMatchObject({ deleted_at: null, merged_into_id: null });
      expect(await unmerge(client, first)).toBe(2);
      expect((await titlesOf(client, 'invoice_id', one.invoice_id)).map((t) => [t.id, t.amount])).toEqual([[one.id, '100.00']]);
      // Título comum não tem mescla para desfazer.
      await expectCode(client, () => unmerge(client, one.id), 'FA361');
    });
  });

  it('só do mesmo fornecedor e filial, em aberto, sem baixa e de nota de compra', async () => {
    await asUser(a.admin.id, async (client) => {
      const [one] = await titleOf(client, emitterA);
      const [two] = await titleOf(client, emitterA);
      const [stranger] = await titleOf(client, emitterB);
      await expectCode(client, () => merge(client, [one.id, stranger.id]), 'FA385');
      // Um só, repetido ou nenhum.
      await expectCode(client, () => merge(client, [one.id]), 'FA361');
      await expectCode(client, () => merge(client, [one.id, one.id]), 'FA361');
      await expectCode(client, () => merge(client, [one.id, two.id], { dueDate: 'amanhã' }), 'FA361');
      await expectCode(client, () => merge(client, [one.id, two.id], { number: 'x'.repeat(61) }), 'FA361');
      // Despesa não entra.
      const expense = await createExpense(client);
      const [parcel] = await titlesOf(client, 'expense_id', expense);
      await expectCode(client, () => merge(client, [one.id, parcel.id]), 'FA384');
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === parcel.id)).toMatchObject({ can_merge: false, can_split: true });
      // Com baixa não entra.
      await pay(client, two.id, { paidOn: today, principal: 10, method: 'pix' });
      await expectCode(client, () => merge(client, [one.id, two.id]), 'FA383');
      await expectCode(client, () => merge(client, [one.id, '019a0000-0000-7000-8000-00000000ffff']), 'FA006');
      await immediate(client);
    });
  });

  it('a nota com boleto mesclado não tem o lançamento desfeito enquanto a mescla existir', async () => {
    await asUser(a.admin.id, async (client) => {
      const [one] = await titleOf(client, emitterA);
      const [two] = await titleOf(client, emitterA);
      const id = await merge(client, [one.id, two.id]);
      const dropEntry = () => client.query('SELECT app.delete_purchase_entry($1, $2)', [one.invoice_id, 'Nota lançada na filial errada']);
      await expectCode(client, dropEntry, 'FA387');
      await unmerge(client, id);
      await dropEntry();
      expect(await titlesOf(client, 'invoice_id', one.invoice_id)).toEqual([]);
    });
  });
});

describe('dividir boleto', () => {
  it('divide em partes que somam o valor, na mesma nota; os ajustes vão para a primeira', async () => {
    await asUser(a.admin.id, async (client) => {
      const [title, keep] = await titleOf(client, emitterA, [{ due_date: dayOffset(10), amount: 100, number: 'BOL-9', discount: 4 }, { due_date: dayOffset(40), amount: 50 }]);
      const ids = await split(client, title.id, [
        { amount: 60, dueDate: dayOffset(10) }, { amount: '25.50', dueDate: dayOffset(20), number: ' bol-9b ' }, { amount: 14.5, dueDate: dayOffset(30) },
      ]);
      expect(ids).toHaveLength(3);
      const original = await rowOf(client, title.id);
      expect(original.deleted_at).not.toBeNull();
      expect(original).toMatchObject({ removal_reason: 'DIVIDIDO EM PARTES', removed_by: a.admin.id, invoice_id: title.invoice_id });
      const titles = await titlesOf(client, 'invoice_id', title.invoice_id);
      expect(titles.map((t) => [t.line, t.number, t.amount, t.discount, t.split_from_id, t.confirmation_id === title.confirmation_id])).toEqual([
        [2, keep.number, '50.00', '0.00', null, true],
        [3, 'BOL-9', '60.00', '4.00', title.id, true],
        [4, 'BOL-9B', '25.50', '0.00', title.id, true],
        [5, 'BOL-9', '14.50', '0.00', title.id, true],
      ]);
      const row = (await list(client, { status: 'all' })).rows.find((r) => r.id === ids[0]);
      expect(row).toMatchObject({ amount: 60, balance: 56, can_split: true, split_from: { line: 1, number: 'BOL-9', amount: 100 } });
      // Uma parte pode ser dividida de novo.
      expect(await split(client, ids[0], [{ amount: 30, dueDate: dayOffset(11) }, { amount: 30, dueDate: dayOffset(12) }])).toHaveLength(2);
    });
  });

  it('parcela de despesa também divide, e a despesa continua fechando', async () => {
    await asUser(a.admin.id, async (client) => {
      const expense = await createExpense(client);
      const [parcel] = await titlesOf(client, 'expense_id', expense);
      await split(client, parcel.id, [{ amount: 100, dueDate: dayOffset(5) }, { amount: 200, dueDate: dayOffset(35) }]);
      await immediate(client);
      expect((await titlesOf(client, 'expense_id', expense)).map((t) => [t.line, t.amount, t.expense_id === expense])).toEqual([[2, '100.00', true], [3, '200.00', true]]);
    });
  });

  it('recusa soma diferente, partes inválidas, título com baixa e quem não tem a permissão', async () => {
    let titleId;
    await asUser(a.admin.id, async (client) => {
      const [title, paid] = await titleOf(client, emitterA, [{ due_date: dayOffset(10), amount: 100 }, { due_date: dayOffset(40), amount: 50 }]);
      titleId = title.id;
      await expectCode(client, () => split(client, title.id, [{ amount: 60, dueDate: dayOffset(10) }, { amount: 39.99, dueDate: dayOffset(20) }]), 'FA388');
      for (const parts of [
        [{ amount: 100, dueDate: dayOffset(10) }], 'duas', null,
        [{ amount: 0, dueDate: dayOffset(10) }, { amount: 100, dueDate: dayOffset(20) }],
        [{ amount: 50, dueDate: 'ontem' }, { amount: 50, dueDate: dayOffset(20) }],
        [{ amount: 50 }, { amount: 50, dueDate: dayOffset(20) }],
        [{ amount: 50, dueDate: dayOffset(10), number: 7 }, { amount: 50, dueDate: dayOffset(20) }],
        [7, { amount: 100, dueDate: dayOffset(20) }],
      ]) {
        await expectCode(client, () => split(client, title.id, parts), 'FA361');
      }
      await pay(client, paid.id, { paidOn: today, principal: 10, method: 'pix' });
      await expectCode(client, () => split(client, paid.id, [{ amount: 25, dueDate: dayOffset(10) }, { amount: 25, dueDate: dayOffset(20) }]), 'FA383');
      // Nada mudou no título.
      expect(await rowOf(client, title.id)).toMatchObject({ deleted_at: null, amount: '100.00' });
      await client.query('COMMIT');
      await client.query('BEGIN');
    });
    const parts = [{ amount: 50, dueDate: dayOffset(10) }, { amount: 50, dueDate: dayOffset(20) }];
    for (const user of [payer, viewer]) {
      await asUser(user.id, async (client) => {
        await expectCode(client, () => split(client, titleId, parts), 'FA002');
        expect((await list(client, { status: 'all' })).rows.find((r) => r.id === titleId)).toMatchObject({ can_split: false, can_merge: false });
      });
    }
    await asUser(b.admin.id, async (client) => {
      await expectCode(client, () => split(client, titleId, parts), 'FA006');
    });
    await asUser(editor.id, async (client) => {
      expect(await split(client, titleId, parts)).toHaveLength(2);
    });
  });
});
