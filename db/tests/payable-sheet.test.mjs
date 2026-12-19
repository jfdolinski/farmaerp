import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser, submitFullCount } from './helpers.mjs';

// Contas a pagar em planilha (0284): edição na linha com a permissão payables.edit, baixa de vários
// títulos de uma vez, filtros de fornecedores, origem e tipo de despesa, e as somas dos cards.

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
async function reviewInvoice(client) {
  const emitter = branchCnpj(randomRoot(), 1);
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

describe('edição na linha', () => {
  it('muda vencimento, número, valor (com motivo) e ajustes, e grava o histórico', async () => {
    await asUser(a.admin.id, async (client) => {
      const [title] = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 100 }]);
      // Só o que vem no pedido muda.
      expect(await edit(client, title.id, { dueDate: dayOffset(20) })).toMatchObject({ due_date: dayOffset(20), amount: 100, amount_due: 100 });
      expect(await edit(client, title.id, { number: '  bol-77 ' })).toMatchObject({ number: 'BOL-77', due_date: dayOffset(20) });
      expect(await edit(client, title.id, { amount: '120.50', reason: 'Boleto veio com outro valor' })).toMatchObject({ amount: 120.5, amount_due: 120.5 });
      expect(await edit(client, title.id, { discount: 5, bankFee: 2.5 })).toMatchObject({ discount: 5, surcharge: 0, bank_fee: 2.5, amount_due: 118 });
      // Sem mudança, nada no histórico.
      await edit(client, title.id, { dueDate: dayOffset(20), number: 'BOL-77' });
      const edits = (await client.query('SELECT * FROM purchase_payable_edit WHERE payable_id = $1 ORDER BY created_at, id', [title.id])).rows;
      expect(edits.map((h) => [h.previous_number, h.number, h.previous_amount, h.amount, h.reason, h.user_id])).toEqual([
        [title.number, title.number, '100.00', '100.00', null, a.admin.id],
        [title.number, 'BOL-77', '100.00', '100.00', null, a.admin.id],
        ['BOL-77', 'BOL-77', '100.00', '120.50', 'BOLETO VEIO COM OUTRO VALOR', a.admin.id],
      ]);
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_payable_adjustment WHERE payable_id = $1', [title.id])).rows[0].n).toBe(1);
      const row = (await list(client, { status: 'all' })).rows.find((r) => r.id === title.id);
      expect(row).toMatchObject({ can_edit: true, number: 'BOL-77', amount: 120.5, balance: 118, due_date: dayOffset(20) });
      expect(row.edits).toHaveLength(3);
      expect(row.edits[2]).toMatchObject({ previous_amount: 100, amount: 120.5, user_name: a.admin.name });
    });
  });

  it('valor de título de nota pede o motivo; de despesa, muda na despesa', async () => {
    await asUser(a.admin.id, async (client) => {
      const [title] = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 100 }]);
      await expectCode(client, () => edit(client, title.id, { amount: 90 }), 'FA362');
      await expectCode(client, () => edit(client, title.id, { amount: 90, reason: 'abc' }), 'FA362');
      const expense = await createExpense(client);
      const [parcel] = await titlesOf(client, 'expense_id', expense);
      await expectCode(client, () => edit(client, parcel.id, { amount: 250, reason: 'Conta veio menor' }), 'FA360');
      // O resto da parcela muda.
      expect(await edit(client, parcel.id, { dueDate: dayOffset(8), discount: 10 })).toMatchObject({ due_date: dayOffset(8), amount: 300, amount_due: 290 });
      await immediate(client);
    });
  });

  it('com baixa, só vencimento e número; direto na tabela, nada', async () => {
    await asUser(a.admin.id, async (client) => {
      const [title] = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 100 }]);
      await pay(client, title.id, { paidOn: today, principal: 40, method: 'pix' });
      await expectCode(client, () => edit(client, title.id, { amount: 110, reason: 'Valor corrigido' }), 'FA344');
      await expectCode(client, () => edit(client, title.id, { discount: 1 }), 'FA344');
      expect(await edit(client, title.id, { dueDate: dayOffset(15), number: 'NOVO' })).toMatchObject({ due_date: dayOffset(15), number: 'NOVO' });
    });
    // Fora de app.edit_payable, vencimento, número e valor continuam travados.
    const [row] = (await ownerPool.query('SELECT id FROM purchase_payable WHERE deleted_at IS NULL LIMIT 1')).rows;
    if (row) {
      for (const change of ["due_date = due_date + 1", "number = 'X1'", 'amount = amount + 1']) {
        await expect(ownerPool.query(`UPDATE purchase_payable SET ${change} WHERE id = $1`, [row.id]), change).rejects.toSatisfy(hasCode('FA104'));
      }
    }
  });

  it('dados inválidos, sem a permissão e outro grupo são recusados', async () => {
    let titleId;
    await asUser(a.admin.id, async (client) => {
      const [title] = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 100 }]);
      titleId = title.id;
      for (const data of [
        { dueDate: 'ontem' }, { dueDate: '1999-12-31' }, { dueDate: 5 }, { number: 'x'.repeat(61) }, { number: 7 },
        { amount: 0, reason: 'Valor zerado' }, { amount: -5, reason: 'Valor negativo' }, { amount: '1.234', reason: 'Três casas' },
        { discount: 100 }, { discount: -1 }, { reason: 'x'.repeat(301), dueDate: dayOffset(3) }, { reason: 9, dueDate: dayOffset(3) },
      ]) {
        await expectCode(client, () => edit(client, title.id, data), 'FA361');
      }
      await client.query('COMMIT');
      await client.query('BEGIN');
    });
    // Quem só dá baixa não edita, e a lista diz isso.
    await asUser(payer.id, async (client) => {
      await expectCode(client, () => edit(client, titleId, { dueDate: dayOffset(3) }), 'FA002');
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === titleId)).toMatchObject({ can_edit: false, can_pay: true });
    });
    // Quem só edita vê a lista e edita, mas não dá baixa.
    await asUser(editor.id, async (client) => {
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === titleId)).toMatchObject({ can_edit: true, can_pay: false });
      expect(await edit(client, titleId, { dueDate: dayOffset(3) })).toMatchObject({ due_date: dayOffset(3) });
      await expectCode(client, () => pay(client, titleId, { paidOn: today, principal: 10, method: 'pix' }), 'FA002');
    });
    await asUser(b.admin.id, async (client) => {
      await expectCode(client, () => edit(client, titleId, { dueDate: dayOffset(3) }), 'FA006');
    });
  });
});

describe('baixa de vários títulos', () => {
  it('baixa o saldo de cada um, com a mesma data, forma e observação', async () => {
    await asUser(a.admin.id, async (client) => {
      const titles = await invoiceTitles(client, [{ due_date: dayOffset(5), amount: 60, discount: 10 }, { due_date: dayOffset(35), amount: 40 }]);
      await pay(client, titles[1].id, { paidOn: today, principal: 15, method: 'pix' });
      const result = await payMany(client, titles.map((t) => t.id), { paidOn: today, method: 'transfer', note: 'Lote da semana', interest: 9, discount: 9 });
      expect(result).toEqual({ paid: 2, total: 75, failed: [] });
      const after = await titlesOf(client, 'invoice_id', titles[0].invoice_id);
      expect(after.map((t) => [t.status, t.paid_principal])).toEqual([['paid', '50.00'], ['paid', '40.00']]);
      const payments = (await client.query("SELECT principal, interest, discount, method, note FROM purchase_payable_payment WHERE payable_id = $1 AND method = 'transfer'", [titles[0].id])).rows;
      expect(payments).toEqual([{ principal: '50.00', interest: '0.00', discount: '0.00', method: 'transfer', note: 'LOTE DA SEMANA' }]);
    });
  });

  it('com algum recusado, nenhum é baixado e a resposta diz qual', async () => {
    await asUser(a.admin.id, async (client) => {
      const titles = await invoiceTitles(client, [{ due_date: dayOffset(5), amount: 60 }, { due_date: dayOffset(35), amount: 40 }]);
      await pay(client, titles[1].id, { paidOn: today, principal: 40, method: 'pix' });
      const missing = '019a0000-0000-7000-8000-00000000ffff';
      const result = await payMany(client, [titles[0].id, titles[1].id, missing], { paidOn: today, method: 'boleto' });
      expect(result.paid).toBe(0);
      expect(result.total).toBe(0);
      expect(result.failed).toEqual(expect.arrayContaining([{ id: titles[1].id, code: 'FA659' }, { id: missing, code: 'FA006' }]));
      expect(result.failed).toHaveLength(2);
      // O que era válido não foi baixado.
      expect((await titlesOf(client, 'invoice_id', titles[0].invoice_id))[0]).toMatchObject({ status: 'open', paid_principal: '0.00' });
      // Dados da baixa inválidos recusam todos.
      expect((await payMany(client, [titles[0].id], { paidOn: dayOffset(3), method: 'boleto' })).failed).toEqual([{ id: titles[0].id, code: 'FA659' }]);
      await expectCode(client, () => payMany(client, [], { paidOn: today, method: 'boleto' }), 'FA659');
    });
    await asUser(viewer.id, async (client) => {
      const [any] = (await list(client, { status: 'open' })).rows;
      if (any) expect((await payMany(client, [any.id], { paidOn: today, method: 'boleto' })).failed).toEqual([{ id: any.id, code: 'FA002' }]);
    });
  });
});

describe('filtros e somas da lista', () => {
  it('vários fornecedores, origem, tipo de despesa e as somas dos cards', async () => {
    await asUser(a.admin.id, async (client) => {
      const other = (await client.query('SELECT id FROM supplier WHERE economic_group_id = $1 AND id <> $2 LIMIT 1', [a.group.id, supplier.id])).rows[0];
      const water = await createExpense(client, { type: typeId('ÁGUA'), installments: [{ dueDate: dayOffset(0), amount: 300 }] });
      const energy = await createExpense(client, { installments: [{ dueDate: dayOffset(400), amount: 300 }] });
      const [invoiceTitle] = await invoiceTitles(client, [{ due_date: dayOffset(0), amount: 100 }]);
      const [waterTitle] = await titlesOf(client, 'expense_id', water);
      const [energyTitle] = await titlesOf(client, 'expense_id', energy);
      const ids = (rows) => rows.map((r) => r.id);

      const bySupplier = await list(client, { status: 'all', suppliers: [supplier.id] });
      expect(ids(bySupplier.rows)).toEqual(expect.arrayContaining([waterTitle.id, energyTitle.id]));
      expect(ids(bySupplier.rows)).not.toContain(invoiceTitle.id);
      if (other) expect(ids((await list(client, { status: 'all', suppliers: [other.id] })).rows)).not.toContain(waterTitle.id);
      // O filtro antigo de um fornecedor só continua valendo.
      expect(ids((await list(client, { status: 'all', supplier: supplier.id })).rows)).toContain(waterTitle.id);

      const expenses = await list(client, { status: 'all', origin: 'expense' });
      expect(ids(expenses.rows)).toContain(waterTitle.id);
      expect(ids(expenses.rows)).not.toContain(invoiceTitle.id);
      expect(ids((await list(client, { status: 'all', origin: 'invoice' })).rows)).toContain(invoiceTitle.id);

      const onlyWater = await list(client, { status: 'all', expenseTypes: [typeId('ÁGUA')] });
      expect(ids(onlyWater.rows)).toContain(waterTitle.id);
      expect(ids(onlyWater.rows)).not.toContain(energyTitle.id);
      expect(onlyWater.rows.find((r) => r.id === waterTitle.id).expense_type_id).toBe(typeId('ÁGUA'));
      // Listas para os filtros da tela.
      expect(onlyWater.suppliers).toContainEqual({ id: supplier.id, name: 'ENERGIA DOS AJUSTES LTDA' });
      expect(onlyWater.expense_types.map((t) => t.name)).toEqual(expect.arrayContaining(['ÁGUA', 'ENERGIA']));

      // Cards: seguem fornecedor, origem e tipo, mas não as datas nem a situação da lista.
      const scoped = await list(client, { status: 'paid', from: dayOffset(900), suppliers: [supplier.id], expenseTypes: [typeId('ÁGUA')] });
      expect(scoped.rows).toEqual([]);
      expect(scoped.totals.today.count).toBeGreaterThanOrEqual(1);
      expect(scoped.totals.week.amount).toBeGreaterThanOrEqual(scoped.totals.today.amount);
      expect(scoped.totals.open.amount).toBeGreaterThanOrEqual(scoped.totals.week.amount);
      const before = (await list(client, { suppliers: [supplier.id], expenseTypes: [typeId('ÁGUA')] })).totals;
      await pay(client, waterTitle.id, { paidOn: today, principal: 300, method: 'pix' });
      const after = (await list(client, { suppliers: [supplier.id], expenseTypes: [typeId('ÁGUA')] })).totals;
      expect(before.today.amount - after.today.amount).toBe(300);
      expect(before.open.count - after.open.count).toBe(1);

      for (const filters of [{ origin: 'outra' }, { suppliers: ['x'] }, { expenseTypes: ['x'] }]) {
        await expectCode(client, () => list(client, filters), 'FA005');
      }
      await immediate(client);
    });
  });
});
