import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser, submitFullCount } from './helpers.mjs';

// Contas a pagar (0296): exclusão lógica de títulos em aberto, com a permissão payables.delete e o
// motivo; o título excluído continua ligado à nota de entrada.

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
let remover;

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
const remove = (client, ids, reason) => client.query('SELECT app.delete_payables($1, $2) AS x', [ids, reason]).then((r) => r.rows[0].x);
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
  remover = await userWith('Exclui títulos', ['payables.delete']);
});
afterAll(closePools);

/** Nota com os títulos dados; devolve os títulos. */
async function invoiceTitles(client, titles) {
  const id = await reviewInvoice(client);
  await confirm(client, id, titles);
  return titlesOf(client, 'invoice_id', id);
}

describe('excluir boleto', () => {
  it('exclui títulos em aberto com o motivo; saem da lista e continuam ligados à nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const titles = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 60 }, { due_date: dayOffset(40), amount: 40 }]);
      const before = (await list(client, { status: 'all' })).rows.find((r) => r.id === titles[0].id);
      expect(before).toMatchObject({ can_delete: true });
      expect(await remove(client, [titles[0].id], '  boleto lançado em dobro ')).toEqual({ deleted: 1, total: 60, failed: [] });
      expect((await list(client, { status: 'all' })).rows.some((r) => r.id === titles[0].id)).toBe(false);
      const row = (await client.query('SELECT * FROM purchase_payable WHERE id = $1', [titles[0].id])).rows[0];
      expect(row.deleted_at).not.toBeNull();
      expect(row).toMatchObject({ invoice_id: titles[0].invoice_id, confirmation_id: titles[0].confirmation_id, removal_reason: 'BOLETO LANÇADO EM DOBRO', removed_by: a.admin.id });
      // O outro título da nota fica.
      expect((await titlesOf(client, 'invoice_id', titles[0].invoice_id)).map((t) => t.id)).toEqual([titles[1].id]);
      // Excluído não se exclui de novo.
      expect(await remove(client, [titles[0].id], 'De novo, por engano')).toEqual({ deleted: 0, total: 0, failed: [{ id: titles[0].id, code: 'FA006' }] });
    });
  });

  it('com baixa, de despesa ou com um recusado no lote, nada é excluído', async () => {
    await asUser(a.admin.id, async (client) => {
      const [open, paid] = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 60 }, { due_date: dayOffset(40), amount: 40 }]);
      await pay(client, paid.id, { paidOn: today, principal: 10, method: 'pix' });
      const expense = await createExpense(client);
      const [parcel] = await titlesOf(client, 'expense_id', expense);
      expect(await remove(client, [open.id, paid.id, parcel.id], 'Limpeza dos títulos')).toEqual({
        deleted: 0, total: 0, failed: expect.arrayContaining([{ id: paid.id, code: 'FA380' }, { id: parcel.id, code: 'FA381' }]),
      });
      expect((await titlesOf(client, 'invoice_id', open.invoice_id)).map((t) => t.id)).toEqual([open.id, paid.id]);
      const rows = (await list(client, { status: 'all' })).rows;
      expect(rows.find((r) => r.id === paid.id).can_delete).toBe(false);
      expect(rows.find((r) => r.id === parcel.id).can_delete).toBe(false);
      // Motivo curto ou lista vazia.
      await expectCode(client, () => remove(client, [open.id], 'abc'), 'FA382');
      await expectCode(client, () => remove(client, [open.id], null), 'FA382');
      await expectCode(client, () => remove(client, [], 'Sem título nenhum'), 'FA361');
      await immediate(client);
    });
  });

  it('só com a permissão payables.delete na filial, e só no próprio grupo', async () => {
    let titleId;
    await asUser(a.admin.id, async (client) => {
      const [title] = await invoiceTitles(client, [{ due_date: dayOffset(10), amount: 100 }]);
      titleId = title.id;
      await client.query('COMMIT');
      await client.query('BEGIN');
    });
    for (const user of [payer, editor, viewer]) {
      await asUser(user.id, async (client) => {
        expect(await remove(client, [titleId], 'Sem a permissão')).toEqual({ deleted: 0, total: 0, failed: [{ id: titleId, code: 'FA002' }] });
      });
    }
    await asUser(b.admin.id, async (client) => {
      expect(await remove(client, [titleId], 'Outro grupo')).toEqual({ deleted: 0, total: 0, failed: [{ id: titleId, code: 'FA006' }] });
    });
    // Quem só exclui vê a lista e exclui.
    await asUser(remover.id, async (client) => {
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === titleId)).toMatchObject({ can_delete: true, can_edit: false, can_pay: false });
      expect(await remove(client, [titleId], 'Nota cancelada pelo fornecedor')).toEqual({ deleted: 1, total: 100, failed: [] });
    });
  });
});
