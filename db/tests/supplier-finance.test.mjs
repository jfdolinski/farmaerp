import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser, submitFullCount } from './helpers.mjs';

// Financeiro do fornecedor (0333): formas de pagamento negociadas e taxa de boleto, da rede ou da filial,
// e a conferência dos títulos da nota com o combinado.

let a;
let b;
let today;
let product;
let viewer;
let branchManager;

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

/** Fornecedor cadastrado e o CNPJ dele. */
async function newSupplier(client) {
  const cnpj = branchCnpj(randomRoot(), 1);
  const id = (await client.query('SELECT app.create_supplier($1::jsonb) AS id', [JSON.stringify({ cnpj, legalName: `Distribuidora ${tag()}` })])).rows[0].id;
  return { id, cnpj };
}
/** Nota de R$ 100 do fornecedor, conferida; com as duplicatas do XML, quando dadas. */
async function reviewInvoice(client, supplier, installments) {
  const number = randomInt(1, 999_999_999);
  const xml = `<nfeProc>combinado ${tag()}</nfeProc>`;
  const id = (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
    accessKey: accessKey(supplier.cnpj, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: supplier.cnpj, legalName: 'DISTRIBUIDORA DO COMBINADO LTDA', state: 'SP' },
    totals: { products: '100.00', invoice: '100.00' },
    items: [{ number: 1, supplierCode: `A${tag()}`, barcode: product.barcode, description: 'ITEM DO COMBINADO', ncm: '30049099', cfop: '6102', unit: 'UN',
              quantity: '10.0000', unitPrice: '10', productsValue: '100.00', batches: [] }],
  }), xml, createHash('sha256').update(xml).digest('hex')])).rows[0].id;
  await submitFullCount(client, id);
  if (installments) await client.query('SELECT app.store_purchase_content($1, $2::jsonb, $3::jsonb)', [id, '{}', JSON.stringify(installments)]);
  return id;
}
const save = (client, supplier, data) => client.query('SELECT app.save_supplier_finance($1, $2::jsonb) AS id', [supplier.id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const detail = (client, supplier) => client.query('SELECT app.supplier_finance_detail($1) AS x', [supplier.id]).then((r) => r.rows[0].x);
const screen = (client, id) => client.query('SELECT app.purchase_payable($1) AS x', [id]).then((r) => r.rows[0].x);
const confirm = (client, id, titles = null) => client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb)', [id, titles && JSON.stringify(titles)]);
const list = (client, supplier, filters = {}) =>
  client.query('SELECT app.payables($1::jsonb) AS x', [JSON.stringify({ status: 'all', supplier: supplier.id, ...filters })]).then((r) => r.rows[0].x.rows);
const boleto = (days, more = {}) => ({ method: 'boleto', days, main: true, ...more });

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
    product = { id: (await conn.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto combinado ${tag()}`, barcode })])).rows[0].id, barcode };
    await conn.query('COMMIT');
  } finally {
    conn.release();
  }
  viewer = await userWith('Só vê compras', ['purchases.view']);
  branchManager = await userWith('Compras da filial 1', ['purchases.view', 'purchases.manage']);
});
afterAll(closePools);

describe('cadastro do combinado', () => {
  it('grava o da rede e a exceção da filial, guarda o histórico e não repete sem mudança', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      expect(await detail(client, supplier)).toMatchObject({ can_manage: true, network: null, exceptions: [], history: [] });
      const first = await save(client, supplier, { bankFee: 3.5, options: [boleto([28, 35, 42], { discountPercent: 2 }), { method: 'pix', days: [0] }] });
      expect(await save(client, supplier, { bankFee: '3.50', options: [boleto([28, 35, 42], { discountPercent: 2 }), { method: 'pix', days: [0] }] })).toBe(first);
      expect(await save(client, supplier, { bankFee: 0, options: [boleto([30])] })).not.toBe(first);
      await save(client, supplier, { branch: a.branch1.id, bankFee: null, options: [{ method: 'pix', days: [7], main: true }] });
      const view = await detail(client, supplier);
      expect(view.network).toEqual({ options: [{ method: 'boleto', days: [30], discount_percent: 0, main: true }], bank_fee: 0 });
      expect(view.exceptions).toMatchObject([{ branch_id: a.branch1.id, bank_fee: null, can_manage: true, options: [{ method: 'pix', days: [7] }] }]);
      expect(view.branches.map((x) => x.id)).not.toContain(a.branch1.id);
      expect(view.history).toHaveLength(3);
      expect(view.history.every((h) => h.user_name === a.admin.name && !h.removed)).toBe(true);
      await client.query('SELECT app.remove_supplier_finance($1, $2)', [supplier.id, a.branch1.id]);
      const after = await detail(client, supplier);
      expect(after.exceptions).toEqual([]);
      expect(after.history).toHaveLength(4);
      expect(after.history[0]).toMatchObject({ removed: true, user_name: a.admin.name });
      await expectCode(client, () => client.query('SELECT app.remove_supplier_finance($1, $2)', [supplier.id, a.branch1.id]), 'FA006');
    });
  });

  it('recusa condições inválidas', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      for (const bad of [
        { options: [{ method: 'boleto', days: [28] }] },
        { options: [boleto([28]), boleto([30])] },
        { options: [boleto([])] }, { options: [boleto([35, 28])] }, { options: [boleto([28, 28])] }, { options: [boleto([366])] },
        { options: [boleto([-1])] }, { options: [boleto([1.5])] }, { options: [boleto(['28'])] }, { options: [boleto('28')] },
        { options: [boleto([28], { method: 'fiado' })] }, { options: [boleto([28], { discountPercent: 100 })] },
        { options: [boleto([28], { discountPercent: 1.234 })] }, { options: 'x' }, { options: [1] },
        { bankFee: -1, options: [] }, { bankFee: 1.234, options: [] }, { bankFee: 10000, options: [] }, { bankFee: true, options: [] },
      ]) {
        await expectCode(client, () => save(client, supplier, bad), 'FA418');
      }
    });
  });

  it('quem só vê não grava; a exceção exige a permissão naquela filial; outro grupo não alcança', async () => {
    const conn = await appPool.connect();
    let supplier;
    try {
      await conn.query('BEGIN');
      await setUser(conn, a.admin.id);
      supplier = await newSupplier(conn);
      await save(conn, supplier, { bankFee: 2, options: [boleto([28])] });
      await conn.query('COMMIT');
    } finally {
      conn.release();
    }
    await asUser(viewer.id, async (client) => {
      expect(await detail(client, supplier)).toMatchObject({ can_manage: false, network: { bank_fee: 2 }, branches: [] });
      expect((await client.query('SELECT 1 FROM v_supplier_finance WHERE supplier_id = $1', [supplier.id])).rows).toHaveLength(1);
      await expectCode(client, () => save(client, supplier, { bankFee: 1, options: [] }), 'FA002');
      await expectCode(client, () => client.query('SELECT app.remove_supplier_finance($1, $2)', [supplier.id, a.branch1.id]), 'FA002');
    });
    await asUser(branchManager.id, async (client) => {
      await save(client, supplier, { branch: a.branch1.id, bankFee: 1, options: [] });
      await expectCode(client, () => save(client, supplier, { branch: a.branch2.id, bankFee: 1, options: [] }), 'FA002');
    });
    await asUser(b.admin.id, async (client) => {
      await expectCode(client, () => detail(client, supplier), 'FA006');
      await expectCode(client, () => save(client, supplier, { bankFee: 1, options: [] }), 'FA006');
      expect((await client.query('SELECT 1 FROM v_supplier_finance WHERE supplier_id = $1', [supplier.id])).rows).toEqual([]);
    });
  });
});

describe('sugestão dos títulos', () => {
  it('sem combinado, continua um título na emissão e nada é conferido', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      const id = await reviewInvoice(client, supplier);
      const view = await screen(client, id);
      expect(view).toMatchObject({ source: 'suggested', agreement: null });
      expect(view.suggestion).toEqual([{ number: null, due_date: today, amount: 100 }]);
      await confirm(client, id, view.suggestion);
      expect((await screen(client, id)).confirmed).toMatchObject({ edited: false, agreed_terms: null });
      expect(await list(client, supplier)).toMatchObject([{ terms_issues: [], agreed_due_date: null, agreed_bank_fee: null, agreed_titles: null }]);
      expect(await list(client, supplier, { terms: 'off' })).toEqual([]);
    });
  });

  it('com combinado, uma parcela por prazo, com a taxa; os centavos fecham o total e nada vai ao custo', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      await save(client, supplier, { bankFee: 3.5, options: [boleto([28, 35, 42], { discountPercent: 2 })] });
      const id = await reviewInvoice(client, supplier);
      const view = await screen(client, id);
      expect(view.source).toBe('terms');
      expect(view.agreement).toMatchObject({ bank_fee: 3.5, branch_exception: false, issued_on: today, options: [{ days: [28, 35, 42], discount_percent: 2 }] });
      expect(view.suggestion).toEqual([
        { number: null, due_date: dayOffset(28), amount: 33.33, bank_fee: 3.5 },
        { number: null, due_date: dayOffset(35), amount: 33.33, bank_fee: 3.5 },
        { number: null, due_date: dayOffset(42), amount: 33.34, bank_fee: 3.5 },
      ]);
      // O que a tela devolve sem mexer é igual à sugestão: não conta como ajustado.
      await confirm(client, id, view.suggestion);
      const done = await screen(client, id);
      expect(done.agreement).toBeNull();
      expect(done.confirmed).toMatchObject({
        edited: false, difference: 0, payable_total: 100,
        agreed_terms: { method: 'boleto', days: [28, 35, 42], bank_fee: 3.5, titles: 3, branch_exception: false, issued_on: today },
      });
      expect(done.confirmed.titles[0]).toMatchObject({ bank_fee: 3.5, agreed_due_date: dayOffset(28), agreed_bank_fee: 3.5 });
      const items = (await client.query('SELECT cost_adjustment FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows;
      expect(items.map((i) => i.cost_adjustment)).toEqual(['0.00']);
      expect((await list(client, supplier)).map((r) => r.terms_issues)).toEqual([[], [], []]);
    });
  });

  it('a exceção da filial vale no lugar do da rede; Pix não leva taxa de boleto', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      await save(client, supplier, { bankFee: 3.5, options: [boleto([28, 35])] });
      await save(client, supplier, { branch: a.branch1.id, bankFee: 2, options: [{ method: 'pix', days: [10], main: true }] });
      const view = await screen(client, await reviewInvoice(client, supplier));
      expect(view.agreement).toMatchObject({ branch_exception: true, bank_fee: 2 });
      expect(view.suggestion).toEqual([{ number: null, due_date: dayOffset(10), amount: 100 }]);
    });
  });

  it('as duplicatas do XML continuam valendo, só com a taxa combinada', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      await save(client, supplier, { bankFee: 3.5, options: [boleto([28])] });
      const id = await reviewInvoice(client, supplier, [{ number: '001', dueDate: dayOffset(20), amount: '100.00' }]);
      const view = await screen(client, id);
      expect(view.source).toBe('xml');
      expect(view.suggestion).toEqual([{ number: '001', due_date: dayOffset(20), amount: 100, bank_fee: 3.5 }]);
    });
  });
});

describe('conferência com o combinado', () => {
  it('aponta prazo menor, taxa maior e número de parcelas; mudar o cadastro depois não mexe nos lançados', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      await save(client, supplier, { bankFee: 3, options: [boleto([28, 35])] });
      const id = await reviewInvoice(client, supplier);
      await confirm(client, id, [
        { due_date: dayOffset(35), amount: 40, bank_fee: 5 }, { due_date: dayOffset(20), amount: 60, bank_fee: 3 },
      ]);
      let rows = await list(client, supplier);
      // O que vence antes se compara com o primeiro prazo, em qualquer ordem que tenha sido digitado.
      expect(rows.map((r) => [r.due_date, r.agreed_due_date, r.terms_issues])).toEqual([
        [dayOffset(20), dayOffset(28), ['due']], [dayOffset(35), dayOffset(35), ['fee']]]);
      expect(await list(client, supplier, { terms: 'off' })).toHaveLength(2);
      await save(client, supplier, { bankFee: 9, options: [boleto([1])] });
      expect((await list(client, supplier)).map((r) => r.terms_issues)).toEqual([['due'], ['fee']]);
      // Corrigir o título tira do filtro.
      await client.query('SELECT app.edit_payable($1, $2::jsonb)', [rows[0].id, JSON.stringify({ dueDate: dayOffset(28) })]);
      rows = await list(client, supplier, { terms: 'off' });
      expect(rows.map((r) => r.terms_issues)).toEqual([['fee']]);

      const single = await reviewInvoice(client, supplier);
      await save(client, supplier, { bankFee: null, options: [boleto([28, 35])] });
      await confirm(client, single, [{ due_date: dayOffset(28), amount: 100, bank_fee: 50 }]);
      const other = (await list(client, supplier)).find((r) => r.invoice_id === single);
      // Sem taxa combinada, a taxa não é conferida.
      expect(other).toMatchObject({ terms_issues: ['count'], agreed_titles: 2, confirmed_titles: 1, agreed_bank_fee: null });
    });
  });

  it('compara com a forma negociada que serve, não só com a principal', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      await save(client, supplier, { bankFee: null, options: [boleto([28, 35, 42]), { method: 'pix', days: [15] }] });
      const id = await reviewInvoice(client, supplier);
      await confirm(client, id, [{ due_date: dayOffset(16), amount: 100 }]);
      expect((await screen(client, id)).confirmed.agreed_terms).toMatchObject({ method: 'pix', days: [15] });
      expect((await list(client, supplier))[0].terms_issues).toEqual([]);
    });
  });

  it('dividir mantém o combinado e a mescla mostra o dos títulos dela', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await newSupplier(client);
      await save(client, supplier, { bankFee: null, options: [boleto([28, 35])] });
      const id = await reviewInvoice(client, supplier);
      await confirm(client, id, [{ due_date: dayOffset(20), amount: 50 }, { due_date: dayOffset(35), amount: 50 }]);
      const [early, late] = await list(client, supplier);
      await client.query('SELECT app.split_payable($1, $2::jsonb)', [early.id, JSON.stringify([
        { amount: 25, dueDate: dayOffset(20) }, { amount: 25, dueDate: dayOffset(30) }])]);
      const parts = (await list(client, supplier)).filter((r) => r.id !== late.id);
      expect(parts.map((r) => [r.agreed_due_date, r.terms_issues])).toEqual([[dayOffset(28), ['due']], [dayOffset(28), []]]);
      await client.query('SELECT app.merge_payables($1::uuid[], $2::jsonb)', [[parts[0].id, late.id], '{}']);
      const merged = (await list(client, supplier)).find((r) => r.is_merge);
      expect(merged.terms_issues).toEqual(['due']);
      await expectCode(client, () => list(client, supplier, { terms: 'x' }), 'FA005');
    });
  });
});
