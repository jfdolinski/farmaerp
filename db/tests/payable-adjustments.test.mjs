import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser, submitFullCount } from './helpers.mjs';
import { boleto } from './payment-codes.mjs';

// Desconto, acréscimo e taxa de boleto dos títulos a pagar (0265): no lançamento da nota e da
// despesa, o valor a pagar, a baixa até ele, o ajuste depois (só sem baixa) e o histórico.

let a;
let b;
let today;
let product;
let supplier;
let types;
let payer;
let viewer;
let clerk;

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
});
afterAll(closePools);

describe('ajustes no lançamento', () => {
  it('a nota lança títulos com desconto, acréscimo e taxa; o rateio no custo segue o valor dos títulos', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      await confirm(client, id, [
        { due_date: dayOffset(10), amount: 60, discount: 2.5, surcharge: 1, bank_fee: 3.49 },
        { due_date: dayOffset(40), amount: 40 },
      ]);
      const [first, second] = await titlesOf(client, 'invoice_id', id);
      expect(first).toMatchObject({ amount: '60.00', discount: '2.50', surcharge: '1.00', bank_fee: '3.49', amount_due: '61.99' });
      expect(second).toMatchObject({ amount: '40.00', discount: '0.00', surcharge: '0.00', bank_fee: '0.00', amount_due: '40.00' });
      // Os títulos somam a nota: nada a ratear no custo.
      const items = (await client.query('SELECT cost_adjustment FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows;
      expect(items.map((i) => i.cost_adjustment)).toEqual(['0.00']);
      const view = (await client.query('SELECT app.purchase_payable($1) AS p', [id])).rows[0].p;
      expect(view.confirmed.titles[0]).toMatchObject({ amount: 60, discount: 2.5, surcharge: 1, bank_fee: 3.49, amount_due: 61.99 });
      expect(view.confirmed.payable_total).toBe(100);
      const row = (await list(client, { status: 'all' })).rows.find((r) => r.id === first.id);
      expect(row).toMatchObject({ amount: 60, amount_due: 61.99, balance: 61.99, discount: 2.5, surcharge: 1, bank_fee: 3.49, can_adjust: true, adjustments: [] });
    });
  });

  it('código de barras dos títulos da nota: guarda, mostra, e o que não confere ou se repete é recusado', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      const [one, two] = [1, 2].map(() => boleto({ amount: 50, due: dayOffset(10), free: String(randomInt(1e12)) }));
      const lines = (first, second) => [{ due_date: dayOffset(10), amount: 50, barcode: first }, { due_date: dayOffset(40), amount: 50, barcode: second }];
      await expectCode(client, () => confirm(client, id, lines('123', null)), 'FA443');
      await client.query('SAVEPOINT s');
      await expect(confirm(client, id, lines(one.line, one.barcode))).rejects.toMatchObject({ code: '23505', constraint: 'purchase_payable_barcode_key' });
      await client.query('ROLLBACK TO s');
      await confirm(client, id, lines(one.line, two.barcode));
      expect((await titlesOf(client, 'invoice_id', id)).map((t) => t.barcode)).toEqual([one.barcode, two.barcode]);
      const view = (await client.query('SELECT app.purchase_payable($1) AS p', [id])).rows[0].p;
      expect(view.confirmed.titles.map((t) => t.barcode)).toEqual([one.line, two.line]);
    });
  });

  it('informar só o código não conta como título ajustado à mão', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      const { suggestion } = (await client.query('SELECT app.purchase_payable($1) AS p', [id])).rows[0].p;
      const code = boleto({ amount: 100, free: String(randomInt(1e12)) });
      await confirm(client, id, suggestion.map((title) => ({ ...title, barcode: code.barcode })));
      expect((await client.query('SELECT app.purchase_payable($1) AS p', [id])).rows[0].p.confirmed).toMatchObject({ edited: false, titles: [{ barcode: code.line }] });
    });
  });

  it('valores inválidos na nota são recusados', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      for (const extra of [{ discount: -1 }, { surcharge: 0.001 }, { bank_fee: 'dez' }, { discount: 100 }, { discount: 101, surcharge: 0.5 }, { bank_fee: { v: 1 } }]) {
        await expectCode(client, () => confirm(client, id, [{ due_date: dayOffset(10), amount: 100, ...extra }]), 'FA343');
      }
      // O desconto pode ser compensado pelo acréscimo e pela taxa.
      await confirm(client, id, [{ due_date: dayOffset(10), amount: 100, discount: 100, bank_fee: 0.01 }]);
      expect((await titlesOf(client, 'invoice_id', id))[0].amount_due).toBe('0.01');
    });
  });

  it('a despesa lança parcelas com ajustes; "já paga" baixa o valor a pagar', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await createExpense(client, {
        amount: 300,
        installments: [{ dueDate: dayOffset(5), amount: 200, bankFee: 2.9 }, { dueDate: dayOffset(35), amount: 100, discount: 10, surcharge: '1.50' }],
        paid: { paidOn: today, method: 'boleto' },
      });
      await immediate(client);
      const titles = await titlesOf(client, 'expense_id', id);
      expect(titles.map((t) => [t.amount, t.amount_due, t.status, t.paid_principal])).toEqual([
        ['200.00', '202.90', 'paid', '202.90'], ['100.00', '91.50', 'paid', '91.50']]);
      const row = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ status: 'all', month: dayOffset(5).slice(0, 7) })])).rows[0].x.rows.find((r) => r.id === id);
      expect(row).toMatchObject({ amount: 300, amount_due: 294.4, paid: 294.4, balance: 0, status: 'paid' });
      expect(row.titles[0]).toMatchObject({ amount: 200, bank_fee: 2.9, amount_due: 202.9 });
      await expectCode(client, () => createExpense(client, { installments: [{ dueDate: dayOffset(5), amount: 300, discount: 300 }] }), 'FA343');
      await expectCode(client, () => createExpense(client, { installments: [{ dueDate: dayOffset(5), amount: 300, bankFee: -2 }] }), 'FA343');
    });
  });
});

describe('baixa pelo valor a pagar', () => {
  it('a baixa vai até o valor a pagar e marca pago; o painel usa o valor a pagar', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      await confirm(client, id, [{ due_date: dayOffset(3), amount: 100, discount: 5, bank_fee: 2 }]);
      const [title] = await titlesOf(client, 'invoice_id', id);
      expect(title.amount_due).toBe('97.00');
      await expectCode(client, () => pay(client, title.id, { paidOn: today, principal: 97.01, method: 'boleto' }), 'FA659');
      await pay(client, title.id, { paidOn: today, principal: 50, method: 'boleto' });
      let row = (await list(client, { status: 'all' })).rows.find((r) => r.id === title.id);
      expect(row).toMatchObject({ status: 'partial', paid: 50, balance: 47, can_adjust: false });
      await pay(client, title.id, { paidOn: today, principal: 47, method: 'boleto' });
      row = (await list(client, { status: 'all' })).rows.find((r) => r.id === title.id);
      expect(row).toMatchObject({ status: 'paid', paid: 97, balance: 0 });
    });
  });

  it('título com acréscimo aceita baixa acima do valor do documento', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      await confirm(client, id, [{ due_date: dayOffset(3), amount: 100, surcharge: 4, bank_fee: 3 }]);
      const [title] = await titlesOf(client, 'invoice_id', id);
      await pay(client, title.id, { paidOn: today, principal: 107, method: 'pix' });
      const after = (await titlesOf(client, 'invoice_id', id))[0];
      expect(after).toMatchObject({ status: 'paid', paid_principal: '107.00' });
      const finance = (await client.query('SELECT app.dashboard_finance($1::date, $1::date, $2::jsonb) AS x', [dayOffset(3), JSON.stringify({ branch: a.branch1.id })])).rows[0].x;
      expect(finance.payables.due.current).toBeGreaterThanOrEqual(107);
    });
  });
});

describe('ajuste depois do lançamento', () => {
  it('muda sem baixa, grava o histórico e o saldo; sem mudança não registra', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      await confirm(client, id, [{ due_date: dayOffset(10), amount: 100 }]);
      const [title] = await titlesOf(client, 'invoice_id', id);
      expect(await adjust(client, title.id, { discount: 3, surcharge: 0, bankFee: 2.5, reason: '  boleto com taxa ' }))
        .toEqual({ discount: 3, surcharge: 0, bank_fee: 2.5, amount_due: 99.5 });
      expect((await titlesOf(client, 'invoice_id', id))[0]).toMatchObject({ amount: '100.00', discount: '3.00', bank_fee: '2.50', amount_due: '99.50' });
      await adjust(client, title.id, { discount: 3, bankFee: 2.5 });
      await adjust(client, title.id, { surcharge: '1.20' });
      const history = (await client.query('SELECT * FROM purchase_payable_adjustment WHERE payable_id = $1 ORDER BY created_at, id', [title.id])).rows;
      expect(history.map((h) => [h.previous_discount, h.previous_surcharge, h.previous_bank_fee, h.discount, h.surcharge, h.bank_fee, h.reason, h.user_id])).toEqual([
        ['0.00', '0.00', '0.00', '3.00', '0.00', '2.50', 'BOLETO COM TAXA', a.admin.id],
        ['3.00', '0.00', '2.50', '0.00', '1.20', '0.00', null, a.admin.id],
      ]);
      const row = (await list(client, { status: 'all' })).rows.find((r) => r.id === title.id);
      expect(row).toMatchObject({ amount_due: 101.2, balance: 101.2 });
      expect(row.adjustments.map((h) => [h.discount, h.surcharge, h.bank_fee, h.reason])).toEqual([[3, 0, 2.5, 'BOLETO COM TAXA'], [0, 1.2, 0, null]]);
      expect(row.adjustments[0].user_name).toBe(a.admin.name);
    });
  });

  it('com baixa não ajusta (nem direto na tabela); estornada, volta a ajustar', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      await confirm(client, id, [{ due_date: dayOffset(10), amount: 100 }]);
      const [title] = await titlesOf(client, 'invoice_id', id);
      const payment = await pay(client, title.id, { paidOn: today, principal: 10, method: 'pix' });
      await expectCode(client, () => adjust(client, title.id, { bankFee: 1 }), 'FA344');
      await client.query('SELECT app.reverse_payable_payment($1, $2)', [payment, 'Baixa por engano']);
      await adjust(client, title.id, { bankFee: 1 });
      expect((await titlesOf(client, 'invoice_id', id))[0].amount_due).toBe('101.00');
    });
    // O banco segura a regra mesmo fora da função.
    const conn = await appPool.connect();
    let paidTitle;
    try {
      await conn.query('BEGIN');
      await setUser(conn, a.admin.id);
      const id = await reviewInvoice(conn);
      await confirm(conn, id, [{ due_date: dayOffset(10), amount: 100 }]);
      paidTitle = (await titlesOf(conn, 'invoice_id', id))[0].id;
      await pay(conn, paidTitle, { paidOn: today, principal: 10, method: 'pix' });
      await conn.query('COMMIT');
    } finally {
      conn.release();
    }
    const owner = await ownerPool.connect();
    try {
      await owner.query('BEGIN');
      await expect(owner.query('UPDATE purchase_payable SET bank_fee = bank_fee + 1 WHERE id = $1', [paidTitle])).rejects.toSatisfy(hasCode('FA344'));
    } finally {
      await owner.query('ROLLBACK');
      owner.release();
    }
  });

  it('valores inválidos, motivo longo, sem permissão e outro grupo são recusados', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await reviewInvoice(client);
      await confirm(client, id, [{ due_date: dayOffset(10), amount: 100 }]);
      const [title] = await titlesOf(client, 'invoice_id', id);
      for (const data of [{ discount: -0.01 }, { discount: 100 }, { bankFee: 1.234 }, { surcharge: 'muito' }, { surcharge: 10_000_000_000 },
        { reason: 'x'.repeat(301) }, { reason: 12 }]) {
        await expectCode(client, () => adjust(client, title.id, data), 'FA343');
      }
      await expectCode(client, () => client.query('SELECT app.set_payable_adjustments($1, $2::jsonb)', [title.id, '[1]']), 'FA343');
      await expectCode(client, () => adjust(client, a.branch1.id, { discount: 1 }), 'FA006');
      // Quem só vê compras vê o título, sem poder ajustar.
      await setUser(client, viewer.id);
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === title.id).can_adjust).toBe(false);
      await expectCode(client, () => adjust(client, title.id, { discount: 1 }), 'FA002');
      // Quem lança despesa não ajusta título de nota.
      await setUser(client, clerk.id);
      await expectCode(client, () => adjust(client, title.id, { discount: 1 }), 'FA002');
      // Quem dá baixa ajusta.
      await setUser(client, payer.id);
      expect((await list(client, { status: 'all' })).rows.find((r) => r.id === title.id).can_adjust).toBe(true);
      await adjust(client, title.id, { discount: 1 });
      await setUser(client, b.admin.id);
      await expectCode(client, () => adjust(client, title.id, { discount: 2 }), 'FA006');
    });
  });

  it('título de despesa: quem lança a despesa ajusta; o valor confirmado leva os ajustes', async () => {
    await asUser(clerk.id, async (client) => {
      const id = await createExpense(client);
      await immediate(client);
      const [title] = await titlesOf(client, 'expense_id', id);
      await adjust(client, title.id, { discount: 20, bankFee: 3 });
      await immediate(client);
      expect((await titlesOf(client, 'expense_id', id))[0]).toMatchObject({ amount: '300.00', amount_due: '283.00' });
      const row = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ status: 'all', month: dayOffset(5).slice(0, 7) })])).rows[0].x.rows.find((r) => r.id === id);
      expect(row).toMatchObject({ amount: 300, amount_due: 283, balance: 283, status: 'open' });
    });
    // O valor da despesa ajustado (fatura ou confirmação) refaz o título com os mesmos ajustes; o
    // desconto que zeraria o título novo não passa.
    let id;
    let titleId;
    const conn = await appPool.connect();
    try {
      await conn.query('BEGIN');
      await setUser(conn, a.admin.id);
      id = await createExpense(conn);
      titleId = (await titlesOf(conn, 'expense_id', id))[0].id;
      await adjust(conn, titleId, { discount: 50, bankFee: 3 });
      await conn.query('COMMIT');
    } finally {
      conn.release();
    }
    // Valor ainda a confirmar, como a despesa gerada por programação com valor estimado.
    await ownerPool.query('UPDATE expense SET amount_pending = true WHERE id = $1', [id]);
    await asUser(a.admin.id, async (client) => {
      const confirmAmount = (amount) =>
        client.query('SELECT app.confirm_expense_amount($1, $2::jsonb)', [id, JSON.stringify({ amount, dueDate: dayOffset(6) })]);
      await client.query('SAVEPOINT s1');
      await confirmAmount(320);
      await immediate(client);
      expect((await titlesOf(client, 'expense_id', id))[0]).toMatchObject({ amount: '320.00', discount: '50.00', bank_fee: '3.00', amount_due: '273.00' });
      await client.query('ROLLBACK TO s1');
      await confirmAmount(40);
      await immediate(client);
      expect((await titlesOf(client, 'expense_id', id))[0]).toMatchObject({ amount: '40.00', discount: '0.00', bank_fee: '3.00', amount_due: '43.00' });
    });
  });
});
