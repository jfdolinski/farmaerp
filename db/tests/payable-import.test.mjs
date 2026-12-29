import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

// Contas a pagar (0300): importação de boletos em aberto de outro sistema, com o CPF ou CNPJ do
// fornecedor como chave (fornecedor achado ou cadastrado) e documento + vencimento + número identificando o boleto.

let a;
let b;
let today;
let payer;

function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}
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
const run = (client, rows, apply, branch = a.branch1.id) =>
  client.query('SELECT app.import_payables($1, $2::jsonb, $3) AS x', [branch, JSON.stringify(rows), apply]).then((r) => r.rows[0].x);
const list = (client, filters = {}) => client.query('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)]).then((r) => r.rows[0].x);
const titles = (client, cnpj) =>
  client.query(
    `SELECT p.* FROM purchase_payable p JOIN supplier s ON s.id = p.supplier_id
      WHERE s.cnpj = $1 AND p.economic_group_id = $2 AND p.deleted_at IS NULL ORDER BY p.due_date, p.number`, [cnpj, a.group.id]).then((r) => r.rows);
/** Linha do arquivo como a API entrega (valores com ponto, data aaaa-mm-dd). */
const row = (line, cnpj, changes = {}) => ({
  line, cnpj, name: 'Distribuidora do arquivo ltda', number: `bol-${line}`, due_date: dayOffset(10), amount: '150.00',
  discount: null, surcharge: null, bank_fee: null, ...changes,
});

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  payer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Baixa ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Baixa ${tag()}`])).rows[0];
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'payables.pay'", [role.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [payer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [payer.id, role.id, a.branch1.id]);
});
afterAll(closePools);

describe('importar contas a pagar', () => {
  it('a prévia não grava; a importação cadastra o fornecedor pelo CNPJ e cria os títulos', async () => {
    await asUser(a.admin.id, async (client) => {
      const known = branchCnpj(randomRoot(), 1);
      const fresh = branchCnpj(randomRoot(), 1);
      const supplier = (await client.query('SELECT id FROM supplier WHERE false')).rows[0];
      expect(supplier).toBeUndefined();
      await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name, trade_name) VALUES ($1, $2, $3, $4)',
        [a.group.id, known, `FORNECEDOR CADASTRADO ${tag().toUpperCase()} LTDA`, 'CADASTRADO']);
      const file = [
        row(2, `${known.slice(0, 2)}.${known.slice(2, 5)}.${known.slice(5, 8)}/${known.slice(8, 12)}-${known.slice(12)}`, { name: 'Outro nome no arquivo' }),
        row(3, fresh, { amount: '200.50', discount: '10.00', surcharge: '2.00', bank_fee: '3.50' }),
        row(4, fresh, { due_date: dayOffset(40) }),
      ];
      const preview = await run(client, file, false);
      expect(preview).toMatchObject({ applied: false, branch_id: a.branch1.id, lines: 3, new: 3, existing: 0, refused: 0, amount_new: 496, suppliers_new: 1 });
      expect(preview.rows.map((r) => [r.line, r.status, r.supplier_new, r.supplier_name, r.number, r.amount_due])).toEqual([
        [2, 'new', false, 'CADASTRADO', 'BOL-2', 150],
        [3, 'new', true, 'DISTRIBUIDORA DO ARQUIVO LTDA', 'BOL-3', 196],
        [4, 'new', true, 'DISTRIBUIDORA DO ARQUIVO LTDA', 'BOL-4', 150],
      ]);
      expect(await titles(client, known)).toEqual([]);
      expect((await client.query('SELECT 1 FROM supplier WHERE cnpj = $1', [fresh])).rowCount).toBe(0);

      expect(await run(client, file, true)).toMatchObject({ applied: true, new: 3, existing: 0, refused: 0, suppliers_new: 1 });
      const created = (await client.query('SELECT * FROM supplier WHERE cnpj = $1 AND economic_group_id = $2', [fresh, a.group.id])).rows;
      expect(created.map((s) => s.legal_name)).toEqual(['DISTRIBUIDORA DO ARQUIVO LTDA']);
      const [one] = await titles(client, known);
      expect(one).toMatchObject({
        branch_id: a.branch1.id, invoice_id: null, confirmation_id: null, expense_id: null, is_import: true, is_merge: false,
        line: 1, number: 'BOL-2', amount: '150.00', status: 'open', import_key: `${known}|${dayOffset(10)}|BOL-2`,
      });
      const [first, second] = await titles(client, fresh);
      expect(first).toMatchObject({ supplier_id: created[0].id, amount: '200.50', discount: '10.00', surcharge: '2.00', bank_fee: '3.50', amount_due: '196.00' });
      expect(second).toMatchObject({ number: 'BOL-4', amount: '150.00' });

      // Na lista: marcado como importado, sem nota, e pode tudo o que um título de nota pode.
      const listed = (await list(client, { status: 'all', origin: 'invoice' })).rows.find((r) => r.id === first.id);
      expect(listed).toMatchObject({
        is_import: true, is_merge: false, invoice_id: null, expense_id: null, supplier_name: 'DISTRIBUIDORA DO ARQUIVO LTDA',
        balance: 196, can_pay: true, can_edit: true, can_delete: true, can_merge: true, can_split: true,
      });
      expect((await list(client, { status: 'all', origin: 'expense' })).rows.some((r) => r.id === first.id)).toBe(false);
    });
  });

  it('aceita o CPF do fornecedor pessoa física, com ou sem pontos (0361)', async () => {
    await asUser(a.admin.id, async (client) => {
      const known = cpf();
      const fresh = cpf();
      await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3)', [a.group.id, known, 'LOCADOR CADASTRADO']);
      const masked = `${known.slice(0, 3)}.${known.slice(3, 6)}.${known.slice(6, 9)}-${known.slice(9)}`;
      const file = [row(2, masked), row(3, fresh, { name: 'Maria do imóvel' }), row(4, `AB${fresh}`)];
      const result = await run(client, file, true);
      expect(result).toMatchObject({ new: 2, refused: 1, suppliers_new: 1 });
      expect(result.rows.map((r) => [r.line, r.reason, r.supplier_name])).toEqual([
        [2, null, 'LOCADOR CADASTRADO'], [3, null, 'MARIA DO IMÓVEL'], [4, 'cnpj', 'DISTRIBUIDORA DO ARQUIVO LTDA'],
      ]);
      expect((await titles(client, known)).map((t) => t.number)).toEqual(['BOL-2']);
      expect((await titles(client, fresh)).map((t) => t.number)).toEqual(['BOL-3']);
      expect(await run(client, file, true)).toMatchObject({ new: 0, existing: 2, suppliers_new: 0 });
    });
  });

  it('importar de novo não duplica, nem o que foi excluído, mesclado ou dividido', async () => {
    await asUser(a.admin.id, async (client) => {
      const cnpj = branchCnpj(randomRoot(), 1);
      const file = [row(2, cnpj), row(3, cnpj), row(4, cnpj), row(5, cnpj, { amount: '90.00' })];
      await run(client, file, true);
      const [t2, t3, t4, t5] = await titles(client, cnpj);
      await client.query('SELECT app.delete_payables($1::uuid[], $2)', [[t2.id], 'Boleto já pago no sistema anterior']);
      const merged = (await client.query('SELECT app.merge_payables($1::uuid[], $2::jsonb) AS id', [[t3.id, t4.id], '{}'])).rows[0].id;
      const parts = (await client.query('SELECT app.split_payable($1, $2::jsonb) AS ids',
        [t5.id, JSON.stringify([{ amount: 40, dueDate: dayOffset(10) }, { amount: 50, dueDate: dayOffset(40) }])])).rows[0].ids;
      const live = await titles(client, cnpj);
      expect(live.map((t) => t.id).sort()).toEqual([merged, ...parts].sort());
      // As partes continuam importadas, sem a chave; a mescla é um boleto mesclado.
      expect(live.filter((t) => parts.includes(t.id)).map((t) => [t.is_import, t.import_key, t.split_from_id])).toEqual([[true, null, t5.id], [true, null, t5.id]]);
      expect(live.find((t) => t.id === merged)).toMatchObject({ is_merge: true, is_import: false, amount: '300.00' });

      const again = await run(client, [...file, row(6, cnpj, { number: 'novo' })], true);
      expect(again).toMatchObject({ new: 1, existing: 4, refused: 0, suppliers_new: 0, amount_new: 150 });
      expect(again.rows.map((r) => r.status)).toEqual(['existing', 'existing', 'existing', 'existing', 'new']);
      expect(await titles(client, cnpj)).toHaveLength(4);

      // Baixa normal.
      const added = (await titles(client, cnpj)).find((t) => t.number === 'NOVO');
      await client.query('SELECT app.pay_payable($1, $2::jsonb)', [added.id, JSON.stringify({ paidOn: today, principal: 150, method: 'boleto' })]);
      expect((await titles(client, cnpj)).find((t) => t.id === added.id)).toMatchObject({ status: 'paid' });
    });
  });

  it('recusa a linha com o motivo e importa as outras', async () => {
    await asUser(a.admin.id, async (client) => {
      const cnpj = branchCnpj(randomRoot(), 1);
      const other = branchCnpj(randomRoot(), 1);
      const file = [
        row(2, cnpj),
        row(3, '12345678000100'),
        row(4, '11144477734'),
        row(5, ''),
        row(6, cnpj, { number: '' }),
        row(7, cnpj, { due_date: null }),
        row(8, cnpj, { due_date: '1999-12-31' }),
        row(9, cnpj, { amount: null }),
        row(10, cnpj, { amount: '0.00' }),
        row(11, cnpj, { discount: '150.00' }),
        row(12, cnpj, { surcharge: null, bank_fee: 'x' }),
        row(13, other, { name: ' ' }),
        row(14, cnpj, { number: 'BOL-2', amount: '10.00' }),
        row(15, cnpj, { number: 'x'.repeat(61) }),
      ];
      const preview = await run(client, file, false);
      expect(preview).toMatchObject({ lines: 14, new: 1, existing: 0, refused: 13, amount_new: 150, suppliers_new: 1 });
      expect(preview.rows.map((r) => [r.line, r.reason])).toEqual([
        [2, null], [3, 'cnpj'], [4, 'cnpj'], [5, 'cnpj'], [6, 'number'], [7, 'due_date'], [8, 'due_date'], [9, 'amount'], [10, 'amount'],
        [11, 'adjustments'], [12, 'adjustments'], [13, 'name'], [14, 'duplicate'], [15, 'number'],
      ]);
      expect(await run(client, file, true)).toMatchObject({ applied: true, new: 1, refused: 13 });
      expect((await titles(client, cnpj)).map((t) => [t.number, t.amount])).toEqual([['BOL-2', '150.00']]);
      expect((await client.query('SELECT 1 FROM supplier WHERE cnpj = $1', [other])).rowCount).toBe(0);
    });
  });

  it('pede a permissão na filial, a filial do grupo e um arquivo com linhas', async () => {
    const cnpj = branchCnpj(randomRoot(), 1);
    await asUser(payer.id, async (client) => {
      await expectCode(client, () => run(client, [row(2, cnpj)], false), 'FA002');
    });
    await asUser(a.admin.id, async (client) => {
      await expectCode(client, () => run(client, [], false), 'FA389');
      await expectCode(client, () => run(client, { line: 2 }, false), 'FA389');
      await expectCode(client, () => run(client, Array.from({ length: 5001 }, (_, i) => row(i + 2, cnpj)), false), 'FA389');
      await expectCode(client, () => run(client, [row(2, cnpj)], true, b.branch1.id), 'FA006');
      // O mesmo boleto em outro grupo é outro boleto.
      await run(client, [row(2, cnpj)], true);
    });
    await asUser(b.admin.id, async (client) => {
      expect(await run(client, [row(2, cnpj)], true, b.branch1.id)).toMatchObject({ new: 1, existing: 0, suppliers_new: 1 });
    });
  });
});
