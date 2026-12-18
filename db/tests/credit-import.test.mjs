import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Importação do crediário de outro sistema: uma linha por produto de cada nota; cada nota vira
// venda do sistema anterior com uma parcela no vencimento. Cliente pelo vínculo, pelo CPF ou pela
// escolha da prévia; o número da nota é a chave (importar de novo não duplica).

let a;
let b;
let viewer;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Vê e mexe no crediário, mas não importa.
  const { rows: [role] } = await ownerPool.query(`INSERT INTO role (economic_group_id, name) VALUES ($1, 'Crediário') RETURNING *`, [a.group.id]);
  await ownerPool.query(
    `INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('credit.view', 'credit.manage')`,
    [role.id],
  );
  viewer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Sem importar'])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [viewer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [viewer.id, role.id, a.branch1.id]);
});
afterAll(closePools);

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  for (const n of [9, 10]) {
    const sum = base.reduce((total, digit, i) => total + digit * (n + 1 - i), 0);
    base.push(((sum * 10) % 11) % 10);
  }
  return base.join('');
}

const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const run = (client, rows, choices = {}, apply = true) =>
  client.query('SELECT app.import_credit($1::jsonb, $2::jsonb, $3) AS r', [JSON.stringify(rows), JSON.stringify(choices), apply])
    .then((r) => r.rows[0].r);

/** Arquivo de teste: três clientes (um já cadastrado, um CPF novo, um sem CPF), quatro notas. */
function sample(prefix, known, fresh) {
  let line = 0;
  const row = (customer, name, document, note, issued, due, code, quantity, unit) => ({
    line: (line += 1), branch_cnpj: a.branch1.cnpj, customer_code: `${prefix}-${customer}`, name, document,
    birth_date: customer === 2 ? '1980-05-04' : '1899-12-30', issued_at: `${issued}T00:00:00-03:00`, product_code: code,
    quantity: String(quantity), unit_price: unit.toFixed(2), total: (quantity * unit).toFixed(2), note: `${prefix}${note}`,
    due_date: due,
  });
  return [
    row(1, 'CLIENTE CADASTRADO', known, '01', '2023-01-25', '2023-02-01', `${prefix}-P1`, 1, 13.5),
    row(1, 'CLIENTE CADASTRADO', known, '01', '2023-01-25', '2023-02-01', `${prefix}-XX`, 2, 2.7),
    row(2, 'CLIENTE NOVO', fresh, '02', '2026-12-10', '2027-01-10', `${prefix}-P1`, 1, 20),
    row(3, 'PADARIA DO BAIRRO', '', '03', '2024-03-01', '2024-04-01', `${prefix}-P1`, 3, 5),
    row(3, 'PADARIA DO BAIRRO', '', '04', '2024-03-02', '2024-04-01', `${prefix}-YY`, 1, 9.99),
  ];
}

async function setup(client) {
  const prefix = `L${randomBytes(3).toString('hex')}`;
  const known = cpf();
  const fresh = cpf();
  const existing = (await client.query('SELECT app.create_customer($1::jsonb) AS id', [
    JSON.stringify({ personType: 'individual', document: known, name: 'Cliente já cadastrado' }),
  ])).rows[0].id;
  // Produto com o código do sistema anterior, como na importação de produtos.
  const imported = (await client.query('SELECT app.import_products($1::jsonb, true) AS r', [
    JSON.stringify([{ line: 1, legacy_code: `${prefix}-P1`, barcode: gtin(), name: `Produto ${prefix}` }]),
  ])).rows[0].r;
  expect(imported.failed).toBe(0);
  const productId = (await client.query('SELECT id FROM product WHERE legacy_code = $1', [`${prefix}-P1`])).rows[0].id;
  return { prefix, known, fresh, existing, productId, rows: sample(prefix, known, fresh) };
}

describe('importação do crediário', () => {
  it('prévia: acha pelo CPF, cadastra o novo, pede escolha do sem CPF e não grava nada', async () => {
    await asUser(a.admin.id, async (client) => {
      const s = await setup(client);
      const preview = await run(client, s.rows, {}, false);
      expect(preview).toMatchObject({
        applied: false, branch_id: a.branch1.id, lines: 5, notes: 4, notes_new: 2, notes_existing: 0,
        amount_new: 38.9, customers_created: 1, accounts_opened: 2, unresolved: 1, unknown_products: 2,
        unknown_product_codes: [`${s.prefix}-XX`, `${s.prefix}-YY`],
      });
      const byName = Object.fromEntries(preview.customers.map((c) => [c.name, c]));
      expect(byName['CLIENTE CADASTRADO']).toMatchObject({ status: 'found', customer_id: s.existing, notes: 1 });
      expect(byName['CLIENTE NOVO']).toMatchObject({ status: 'created', document_valid: true });
      expect(byName['PADARIA DO BAIRRO']).toMatchObject({ status: 'choose', customer_id: null, notes: 2, document_valid: false });
      // Nada ficou: nem o cliente novo, nem venda, nem vínculo.
      expect((await client.query('SELECT 1 FROM customer WHERE document = $1', [s.fresh])).rows).toEqual([]);
      expect((await client.query('SELECT 1 FROM legacy_credit_sale WHERE note_number LIKE $1', [`${s.prefix}%`])).rows).toEqual([]);
      expect((await client.query('SELECT 1 FROM customer_legacy_link WHERE legacy_code LIKE $1', [`${s.prefix}%`])).rows).toEqual([]);
      // Importar sem resolver todos é recusado.
      await expectCode(client, () => run(client, s.rows), 'FA338');
    });
  });

  it('importa com as escolhas, abre a conta com limite zero e o crediário mostra a nota com os produtos', async () => {
    // Como dono: as funções internas do crediário não ficam abertas à API.
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const s = await setup(client);
      const company = '11222333000181';
      const result = await run(client, s.rows, { [`${s.prefix}-3`]: { document: company } });
      expect(result).toMatchObject({ applied: true, notes_new: 4, amount_new: 63.89, customers_created: 2, accounts_opened: 3, unresolved: 0 });
      const padaria = (await client.query('SELECT * FROM customer WHERE document = $1 AND economic_group_id = $2', [company, a.group.id])).rows[0];
      expect(padaria).toMatchObject({ name: 'PADARIA DO BAIRRO', person_type: 'company' });
      const created = (await client.query('SELECT birth_date FROM customer WHERE document = $1', [s.fresh])).rows[0];
      expect(created.birth_date.toISOString().slice(0, 10)).toBe('1980-05-04');

      const detail = (await client.query('SELECT app.credit_account_detail($1) AS d', [padaria.id])).rows[0].d;
      const { account } = detail;
      expect(account).toMatchObject({ credit_limit: 0, home_branch_id: a.branch1.id, status: 'active' });
      expect(detail.events[0]).toMatchObject({ kind: 'opened', new_limit: 0, reason: 'Importação do crediário do sistema anterior' });
      const states = (await client.query('SELECT app.credit_states($1) AS s', [account.id])).rows[0].s;
      expect(states.map((st) => [st.due_date, st.amount])).toEqual([['2024-04-01', 15], ['2024-04-01', 9.99]]);
      const sales = (await client.query('SELECT app.credit_open_sales($1) AS s', [account.id])).rows[0].s;
      expect(sales.map((sale) => sale.code)).toEqual([`NF ${s.prefix}03`, `NF ${s.prefix}04`]);
      expect(sales.map((sale) => sale.sale_id).sort()).toEqual(states.map((st) => st.sale_id).sort());
      expect(sales[0].items).toEqual([expect.objectContaining({ name: `Produto ${s.prefix}`.toUpperCase(), quantity: 3, total: 15 })]);
      expect(sales[1].items[0].name).toBe(`Produto do sistema anterior (código ${s.prefix}-YY)`);

      // Vencida desde 2024: multa e juros da filial correm desde o vencimento original.
      expect(detail.installments).toHaveLength(2);
      expect(detail.installments[0]).toMatchObject({ legacy: true, sale_code: `NF ${s.prefix}03`, count: 1 });
      expect(detail.installments[0].position.fee).toBeGreaterThan(0);
      expect(detail.installments[0].position.interest).toBeGreaterThan(0);
      expect(detail.summary.overdue_principal).toBe(24.99);
      expect(detail.summary.charges_open).toBeGreaterThan(0);

      // A conta que já existia não muda; a venda do sistema anterior não entra nas vendas nem no estoque.
      expect((await client.query('SELECT 1 FROM sale WHERE customer_id = $1', [padaria.id])).rows).toEqual([]);
      expect((await client.query('SELECT 1 FROM stock_movement WHERE product_id = $1', [s.productId])).rows).toEqual([]);
    });
  });

  it('importar de novo não duplica e lembra o cliente escolhido', async () => {
    // Como dono: as funções internas do crediário não ficam abertas à API.
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const s = await setup(client);
      await run(client, s.rows, { [`${s.prefix}-3`]: { customer_id: s.existing } });
      const again = await run(client, s.rows);
      expect(again).toMatchObject({ notes_new: 0, notes_existing: 4, amount_new: 0, customers_created: 0, accounts_opened: 0, unresolved: 0 });
      expect(again.customers.map((c) => c.status).sort()).toEqual(['linked', 'linked', 'linked']);
      // O cliente já cadastrado ficou com a nota dele e as duas da padaria (escolhido na prévia).
      const { account } = (await client.query('SELECT app.credit_account_detail($1) AS d', [s.existing])).rows[0].d;
      const states = (await client.query('SELECT app.credit_states($1) AS s', [account.id])).rows[0].s;
      expect(states).toHaveLength(3);
      // Uma nota nova no arquivo entra sozinha.
      const extra = { ...s.rows[0], line: 9, note: `${s.prefix}05`, product_code: `${s.prefix}-P1` };
      expect(await run(client, [...s.rows, extra])).toMatchObject({ notes_new: 1, notes_existing: 4 });
    });
  });

  it('recusa nota inconsistente, filial de fora, documento inválido e quem não tem a permissão', async () => {
    await asUser(a.admin.id, async (client) => {
      const s = await setup(client);
      const mixed = s.rows.map((row, i) => (i === 1 ? { ...row, due_date: '2023-03-01' } : row));
      await expectCode(client, () => run(client, mixed, {}, false), 'FA340');
      await expectCode(client, () => run(client, s.rows.map((row) => ({ ...row, branch_cnpj: b.branch1.cnpj })), {}, false), 'FA339');
      await expectCode(client, () => run(client, [s.rows[0], { ...s.rows[2], branch_cnpj: a.branch2.cnpj }], {}, false), 'FA339');
      await expectCode(client, () => run(client, s.rows, { [`${s.prefix}-3`]: { document: '12345678900' } }, false), 'FA902');
      await expectCode(client, () => run(client, [{ ...s.rows[0], quantity: '0' }], {}, false), 'FA005');
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [viewer.id]);
      await expectCode(client, () => run(client, s.rows, {}, false), 'FA002');
    });
  });
});
