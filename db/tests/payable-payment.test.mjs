import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser } from './helpers.mjs';

// Baixa dos títulos a pagar (parcial, total, juros, desconto e estorno) e a parte de a pagar da aba
// Financeiro do painel.

let a;
let b;
let today;
let viewer;
let product;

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

/** Nota de R$ 100 lançada com dois títulos: R$ 60 vencido há 5 dias e R$ 40 para daqui a 10. */
async function postedInvoice(client, titles = [{ due_date: dayOffset(-5), amount: 60 }, { due_date: dayOffset(10), amount: 40 }]) {
  const emitter = branchCnpj(randomRoot(), 1);
  const number = randomInt(1, 999_999_999);
  const xml = `<nfeProc>titulos ${tag()}</nfeProc>`;
  const id = (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
    accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DOS TITULOS LTDA', state: 'SP' },
    totals: { products: '100.00', invoice: '100.00' },
    items: [{ number: 1, supplierCode: `T${tag()}`, barcode: product.barcode, description: 'ITEM DOS TITULOS', ncm: '30049099', cfop: '6102', unit: 'UN',
              quantity: '10.0000', unitPrice: '10', productsValue: '100.00', batches: [] }],
  }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
  await client.query(
    `SELECT app.submit_purchase_checkin($1, (SELECT jsonb_agg(jsonb_build_object('item_id', it.id, 'quantity', it.quantity))
       FROM purchase_invoice_item it WHERE it.invoice_id = $1 AND it.deleted_at IS NULL))`, [id],
  );
  await client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [id, JSON.stringify(titles)]);
  const payables = (await client.query('SELECT * FROM purchase_payable WHERE invoice_id = $1 AND deleted_at IS NULL ORDER BY line', [id])).rows;
  return { id, payables };
}
const pay = (client, id, data) => client.query('SELECT app.pay_payable($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const payable = (client, id) => client.query('SELECT * FROM purchase_payable WHERE id = $1', [id]).then((r) => r.rows[0]);
const list = (client, filters = {}) => client.query('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)]).then((r) => r.rows[0].x);
const finance = (client, from, to, filters = {}) =>
  client.query('SELECT app.dashboard_finance($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)]).then((r) => r.rows[0].x);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  const barcode = gtin();
  const conn = await appPool.connect();
  let created;
  try {
    await conn.query('BEGIN');
    await setUser(conn, a.admin.id);
    created = { id: (await conn.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto títulos ${tag()}`, barcode })])).rows[0].id };
    await conn.query('COMMIT');
  } finally {
    conn.release();
  }
  product = { id: created.id, barcode };
  // Quem só vê compras (sem baixar).
  const { rows: [role] } = await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só compras títulos') RETURNING *", [a.group.id]);
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'purchases.view'", [role.id]);
  viewer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Vê compras'])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [viewer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [viewer.id, role.id, a.branch1.id]);
});
afterAll(closePools);

describe('baixa dos títulos a pagar', () => {
  it('baixa parcial e total, com juros e desconto; o título acompanha; estorno devolve o saldo', async () => {
    await asUser(a.admin.id, async (client) => {
      const { payables: [first] } = await postedInvoice(client);
      expect(first).toMatchObject({ status: 'open', paid_principal: '0.00', paid_at: null });
      const partial = await pay(client, first.id, { paidOn: dayOffset(-1), principal: 20, interest: 1.5, discount: 0.5, method: 'pix', note: ' boleto 1 ' });
      expect(await payable(client, first.id)).toMatchObject({ status: 'partial', paid_principal: '20.00', paid_at: null });
      const row = (await client.query('SELECT * FROM purchase_payable_payment WHERE id = $1', [partial])).rows[0];
      expect(row).toMatchObject({ principal: '20.00', interest: '1.50', discount: '0.50', paid_amount: '21.00', method: 'pix', note: 'boleto 1', paid_by: a.admin.id });
      // Mais que o saldo não pode.
      await expectCode(client, () => pay(client, first.id, { paidOn: today, principal: 40.01, method: 'pix' }), 'FA659');
      await pay(client, first.id, { paidOn: today, principal: 40, method: 'boleto' });
      expect(await payable(client, first.id)).toMatchObject({ status: 'paid', paid_principal: '60.00' });
      // Pago não é vencido, mesmo com o vencimento no passado.
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === first.id)).toMatchObject({ overdue: false, status: 'paid' });
      expect((await payable(client, first.id)).paid_at.toISOString().slice(0, 10)).toBe(today);
      await expectCode(client, () => pay(client, first.id, { paidOn: today, principal: 1, method: 'pix' }), 'FA659');
      // Estorno: sem motivo não; com motivo, volta a parcial; estornar de novo não.
      await expectCode(client, () => client.query('SELECT app.reverse_payable_payment($1, $2)', [partial, 'curt']), 'FA302');
      await client.query('SELECT app.reverse_payable_payment($1, $2)', [partial, 'Pago em duplicidade']);
      expect(await payable(client, first.id)).toMatchObject({ status: 'partial', paid_principal: '40.00', paid_at: null });
      await expectCode(client, () => client.query('SELECT app.reverse_payable_payment($1, $2)', [partial, 'De novo, por engano']), 'FA660');
      const reversed = (await client.query('SELECT reversed_by, reversal_reason FROM purchase_payable_payment WHERE id = $1', [partial])).rows[0];
      expect(reversed).toEqual({ reversed_by: a.admin.id, reversal_reason: 'Pago em duplicidade' });
    });
  });

  it('confere a data, os valores e a forma; quem não tem a permissão não baixa; outro grupo não acha', async () => {
    await asUser(a.admin.id, async (client) => {
      const { payables: [first] } = await postedInvoice(client);
      for (const data of [
        { paidOn: dayOffset(1), principal: 10, method: 'pix' },
        { paidOn: dayOffset(-401), principal: 10, method: 'pix' },
        { paidOn: today, principal: 0, method: 'pix' },
        { paidOn: today, principal: 10.001, method: 'pix' },
        { paidOn: today, principal: 10, interest: -1, method: 'pix' },
        { paidOn: today, principal: 10, interest: 0.001, method: 'pix' },
        { paidOn: today, principal: 10, discount: 11, method: 'pix' },
        { paidOn: today, principal: 10, discount: 0.001, method: 'pix' },
        { paidOn: 'ontem', principal: 10, method: 'pix' },
        { paidOn: today, principal: 'dez', method: 'pix' },
        { paidOn: today, principal: 10, method: 'cheque-especial' },
        { paidOn: today, principal: 10, method: 'pix', note: 'x'.repeat(301) },
      ]) {
        await expectCode(client, () => pay(client, first.id, data), 'FA659');
      }
      await pay(client, first.id, { paidOn: dayOffset(-400), principal: 10, method: 'cash' });
      await expectCode(client, () => pay(client, a.branch1.id, { paidOn: today, principal: 1, method: 'pix' }), 'FA006');
      await client.query("SELECT set_config('app.user_id', $1, true)", [viewer.id]);
      await expectCode(client, () => pay(client, first.id, { paidOn: today, principal: 1, method: 'pix' }), 'FA002');
      const payment = (await client.query('SELECT id FROM purchase_payable_payment WHERE payable_id = $1', [first.id])).rows[0].id;
      await expectCode(client, () => client.query('SELECT app.reverse_payable_payment($1, $2)', [payment, 'Sem permissão']), 'FA002');
      // Quem só vê compras vê a lista, sem poder baixar.
      const rows = (await list(client)).rows.filter((r) => r.invoice_id === first.invoice_id);
      expect(rows.map((r) => r.can_pay)).toEqual([false, false]);
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => pay(client, first.id, { paidOn: today, principal: 1, method: 'pix' }), 'FA006');
      await expectCode(client, () => client.query('SELECT app.reverse_payable_payment($1, $2)', [payment, 'Outro grupo']), 'FA006');
      expect((await list(client)).rows.some((r) => r.id === first.id)).toBe(false);
    });
  });

  it('a lista filtra por situação, vencimento, filial e fornecedor e traz as baixas', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id: invoiceId, payables: [first, second] } = await postedInvoice(client);
      const before = async (filters) => (await list(client, filters)).rows.filter((r) => r.invoice_id === invoiceId).map((r) => r.id);
      expect(await before({ status: 'overdue' })).toEqual([first.id]);
      expect(await before({ status: 'open' })).toEqual([first.id, second.id]);
      // Outro fornecedor: nada desta nota.
      expect(await before({ status: 'all', supplier: '019a0000-0000-7000-8000-00000000ffff' })).toEqual([]);
      // Quem não vê compras nem dá baixa não vê os títulos.
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.oneBranchUser.id]);
      expect((await list(client, { status: 'all' })).rows).toEqual([]);
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      await pay(client, second.id, { paidOn: today, principal: 40, method: 'transfer' });
      const mine = async (filters) => (await list(client, filters)).rows.filter((r) => r.invoice_id === invoiceId).map((r) => r.id);
      expect(await mine({})).toEqual([first.id]);
      expect(await mine({ status: 'overdue' })).toEqual([first.id]);
      expect(await mine({ status: 'paid' })).toEqual([second.id]);
      expect(await mine({ status: 'all' })).toEqual([first.id, second.id]);
      expect(await mine({ status: 'all', from: dayOffset(0) })).toEqual([second.id]);
      expect(await mine({ status: 'all', to: dayOffset(0) })).toEqual([first.id]);
      expect(await mine({ status: 'all', branch: a.branch2.id })).toEqual([]);
      const supplier = (await client.query('SELECT supplier_id FROM purchase_invoice WHERE id = $1', [invoiceId])).rows[0].supplier_id;
      expect(await mine({ status: 'all', supplier })).toEqual([first.id, second.id]);
      const all = (await list(client, { status: 'all' })).rows.filter((r) => r.invoice_id === invoiceId);
      expect(all[0]).toMatchObject({
        amount: 60, paid: 0, balance: 60, status: 'open', overdue: true, can_pay: true, supplier_name: 'DISTRIBUIDORA DOS TITULOS LTDA',
        branch_name: a.branch1.name, line: 1, payments: [],
      });
      expect(all[1]).toMatchObject({ balance: 0, status: 'paid', overdue: false, payments: [expect.objectContaining({ principal: 40, method: 'transfer', paid_by_name: a.admin.name, reversed_at: null })] });
      for (const filters of [{ status: 'vencido' }, { branch: 'x' }, { from: 'ontem' }]) {
        await expectCode(client, () => list(client, filters), 'FA005');
      }
    });
  });

  it('título baixado não sai da nota; sem baixa, a nota confirmada de novo troca os títulos', async () => {
    await asUser(a.admin.id, async (client) => {
      const titles = [{ due_date: dayOffset(5), amount: 100 }];
      // Sem baixa: estornada e confirmada de novo, os títulos trocam.
      const free = await postedInvoice(client);
      await client.query("SELECT app.reverse_purchase_invoice($1, 'Lançada por engano')", [free.id]);
      await client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [free.id, JSON.stringify(titles)]);
      expect((await client.query('SELECT amount FROM purchase_payable WHERE invoice_id = $1 AND deleted_at IS NULL', [free.id])).rows)
        .toEqual([{ amount: '100.00' }]);
      // Com baixa: não deixa trocar até estornar a baixa.
      const { id, payables: [first] } = await postedInvoice(client);
      const payment = await pay(client, first.id, { paidOn: today, principal: 5, method: 'pix' });
      await client.query("SELECT app.reverse_purchase_invoice($1, 'Lançada por engano')", [id]);
      await expectCode(client, () => client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [id, JSON.stringify(titles)]), 'FA658');
      await client.query('SELECT app.reverse_payable_payment($1, $2)', [payment, 'Nota lançada de novo']);
      await client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [id, JSON.stringify(titles)]);
      // O app não muda as tabelas direto.
      await client.query('SAVEPOINT s');
      await expect(client.query('UPDATE purchase_payable_payment SET note = $2 WHERE id = $1', [payment, 'x'])).rejects.toMatchObject({ code: '42501' });
      await client.query('ROLLBACK TO s');
    });
  });

  it('a baixa não muda depois de gravada; só o estorno, uma vez', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      const { payables: [first] } = await postedInvoice(client);
      const payment = await pay(client, first.id, { paidOn: today, principal: 10, method: 'pix' });
      await expectCode(client, () => client.query('UPDATE purchase_payable_payment SET principal = 5 WHERE id = $1', [payment]), 'FA104');
      for (const [sql, constraint] of [
        ['UPDATE purchase_payable_payment SET reversed_at = now() WHERE id = $1', 'purchase_payable_payment_reversal_check'],
        ["UPDATE purchase_payable_payment SET reversed_at = now(), reversed_by = (SELECT paid_by FROM purchase_payable_payment WHERE id = $1), reversal_reason = 'abc' WHERE id = $1", 'purchase_payable_payment_reason_check'],
        ["UPDATE purchase_payable SET status = 'paid' WHERE id = (SELECT payable_id FROM purchase_payable_payment WHERE id = $1)", 'purchase_payable_status_paid_check'],
        ['UPDATE purchase_payable SET paid_principal = amount + 1 WHERE id = (SELECT payable_id FROM purchase_payable_payment WHERE id = $1)', 'purchase_payable_paid_check'],
      ]) {
        await client.query('SAVEPOINT s');
        await expect(client.query(sql, [payment])).rejects.toMatchObject({ constraint });
        await client.query('ROLLBACK TO s');
      }
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('painel: a pagar', () => {
  it('em aberto, vencido, a vencer e pago no período, com a previsão por semana e os fornecedores', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id: invoiceId, payables: [first, second] } = await postedInvoice(client);
      await pay(client, first.id, { paidOn: dayOffset(-1), principal: 20, interest: 2, discount: 1, method: 'pix' });
      // Baixa estornada e baixa de 8 dias atrás (período anterior).
      const wrong = await pay(client, first.id, { paidOn: today, principal: 5, method: 'pix' });
      await client.query('SELECT app.reverse_payable_payment($1, $2)', [wrong, 'Lançada errada']);
      await pay(client, first.id, { paidOn: dayOffset(-8), principal: 10, method: 'cash' });
      const supplier = (await client.query('SELECT supplier_id FROM purchase_invoice WHERE id = $1', [invoiceId])).rows[0].supplier_id;
      const f = await finance(client, dayOffset(-6), today, { supplier });
      expect(f.period).toEqual({ from: dayOffset(-6), to: today });
      expect(f.previous).toEqual({ from: dayOffset(-13), to: dayOffset(-7) });
      expect(f.payables).toMatchObject({
        open: 70, open_count: 2, overdue: 30, overdue_count: 1,
        due: { current: 60, previous: 0 },
        paid: { current: 21, previous: 10, interest: 2, discount: 1 },
      });
      expect(f.payables.weeks).toHaveLength(8);
      expect(f.payables.weeks[0]).toEqual({ from: today, to: dayOffset(6), amount: 0 });
      expect(f.payables.weeks[1]).toEqual({ from: dayOffset(7), to: dayOffset(13), amount: 40 });
      expect(f.payables.suppliers).toEqual([{ key: supplier, label: 'DISTRIBUIDORA DOS TITULOS LTDA', open: 70, overdue: 30, next_due: dayOffset(10), titles: 2 }]);
      expect((await finance(client, dayOffset(-6), today, { supplier: '019a0000-0000-7000-8000-00000000ffff' })).payables).toMatchObject({ open: 0, open_count: 0 });
      // Título pago sai do aberto.
      await pay(client, second.id, { paidOn: today, principal: 40, method: 'pix' });
      expect((await finance(client, dayOffset(-6), today, { supplier })).payables).toMatchObject({ open: 30, open_count: 1 });
      // Nota estornada e confirmada de novo: os títulos antigos saem do painel.
      const again = await postedInvoice(client);
      const otherSupplier = (await client.query('SELECT supplier_id FROM purchase_invoice WHERE id = $1', [again.id])).rows[0].supplier_id;
      await client.query("SELECT app.reverse_purchase_invoice($1, 'Lançada por engano')", [again.id]);
      await client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [again.id, JSON.stringify([{ due_date: dayOffset(3), amount: 100 }])]);
      expect((await finance(client, dayOffset(-6), today, { supplier: otherSupplier })).payables).toMatchObject({ open: 100, open_count: 1, overdue: 0 });
      // Sem crediário no perfil do Administrador? Ele vê tudo: a parte do crediário vem também.
      expect(f.credit).not.toBeNull();
    });
  });

  it('quem só vê compras vê o a pagar e não o crediário; sem nenhum dos dois não abre; período inválido', async () => {
    await asUser(viewer.id, async (client) => {
      const f = await finance(client, dayOffset(-6), today);
      expect(f.payables).not.toBeNull();
      expect(f.credit).toBeNull();
      await expectCode(client, () => finance(client, today, dayOffset(-1)), 'FA620');
      await expectCode(client, () => finance(client, dayOffset(-400), today), 'FA620');
      await expectCode(client, () => finance(client, dayOffset(-6), today, { branch: 'x' }), 'FA005');
    });
    await asUser(a.oneBranchUser.id, async (client) => {
      await expectCode(client, () => finance(client, dayOffset(-6), today), 'FA002');
    });
  });
});
