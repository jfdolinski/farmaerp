import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';
import { boleto, mod11Rest, utility } from './payment-codes.mjs';

// Código de barras nos títulos a pagar: conferência dos dígitos, o que cada código traz, boleto
// repetido e o lançamento com o código de cada parcela.

let a;
let b;
let today;
let supplier;
let types;

const tag = () => randomBytes(4).toString('hex');
const freeField = () => Array.from({ length: 25 }, () => randomInt(10)).join('');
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
const create = (client, changes = {}) => client.query('SELECT app.create_expense($1::jsonb) AS id', [JSON.stringify({
  branch: a.branch1.id, type: typeId('ENERGIA'), supplier: supplier.id, amount: 100, installments: [{ dueDate: dayOffset(5), amount: 100 }], ...changes,
})]).then((r) => r.rows[0].id);
const read = (client, code) => client.query('SELECT app.read_payment_code($1) AS x', [code]).then((r) => r.rows[0].x);
const titles = (client, id) =>
  client.query('SELECT * FROM purchase_payable WHERE expense_id = $1 AND deleted_at IS NULL ORDER BY line', [id]).then((r) => r.rows);
const setUser = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
const normal = async (code) => (await ownerPool.query('SELECT app.payment_barcode($1) AS x', [code])).rows[0].x;
const dataOf = async (code) => (await ownerPool.query('SELECT app.payment_barcode_data(app.payment_barcode($1)) AS x, app.payment_barcode_line(app.payment_barcode($1)) AS line', [code])).rows[0];
const digits = (text) => text.replace(/\D/g, '');

async function userWith(codes, branch) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Pessoa ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Perfil ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch.id]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query('SELECT app.local_today()::text AS d')).rows[0].d;
  supplier = (await ownerPool.query('INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, $3) RETURNING *',
    [a.group.id, branchCnpj(randomRoot(), 1), 'COMPANHIA DE ENERGIA DO TESTE'])).rows[0];
  types = (await ownerPool.query('SELECT id, name FROM expense_type WHERE economic_group_id = $1', [a.group.id])).rows;
});
afterAll(closePools);

describe('conferência do código', () => {
  // Exemplos publicados: manuais do Itaú e do Santander e contas conferidas pela regra da FEBRABAN.
  const EXAMPLES = [
    ['34196166700000123451101234567880057123457000', '34191101213456788005871234570001616670000012345', 123.45],
    ['03398204600000273719028203356661245780020101', '03399028270335666124357800201014820460000027371', 273.71],
    ['83620000000667800481001809756573100158963608', '836200000005667800481000180975657313001589636081', 66.78],
    ['85890000460524601791606075930508683148300001', '858900004609524601791605607593050865831483000010', 46052.46],
  ];

  it('lê os 44 números, a linha digitável e a linha com pontos e espaços do mesmo jeito', async () => {
    for (const [barcode, line, amount] of EXAMPLES) {
      expect(await normal(barcode)).toBe(barcode);
      expect(await normal(line)).toBe(barcode);
      const { x, line: shown } = await dataOf(barcode);
      expect(x.amount).toBe(amount);
      expect(digits(shown)).toBe(line);
      expect(await normal(shown)).toBe(barcode);
    }
    // Resto 0 no dígito geral da conta de consumo.
    expect(await normal('83800000000570100310200140444030700008190320')).toBe('83800000000570100310200140444030700008190320');
  });

  it('um algarismo trocado, incompleto ou com letra não passa', async () => {
    for (const [barcode, line] of EXAMPLES) {
      for (const code of [barcode, line]) {
        for (const at of [2, 9, 20, 35, code.length - 1]) {
          const wrong = code.slice(0, at) + ((Number(code[at]) + 1) % 10) + code.slice(at + 1);
          expect(await normal(wrong), `${wrong} (posição ${at})`).toBeNull();
        }
      }
      expect(await normal(line.slice(0, -1))).toBeNull();
      expect(await normal(`${barcode.slice(0, 43)}x`)).toBeNull();
    }
    for (const code of [null, '', '   ', '0'.repeat(44), '0'.repeat(47), '1'.repeat(200)]) expect(await normal(code)).toBeNull();
  });

  it('todos os restos do módulo 11, nos dois tipos de código', async () => {
    const seen = { boleto: new Set(), utility: new Set() };
    for (let i = 0; i < 400 && (seen.boleto.size < 11 || seen.utility.size < 11); i += 1) {
      const free = String(i).padStart(25, '7');
      const bank = boleto({ amount: 10 + i, due: dayOffset(3), free });
      const bill = utility({ amount: 10 + i, identifier: '8', free });
      for (const [kind, code, rest] of [
        ['boleto', bank, mod11Rest(bank.barcode.slice(0, 4) + bank.barcode.slice(5))],
        ['utility', bill, mod11Rest(bill.barcode.slice(0, 3) + bill.barcode.slice(4))]]) {
        if (seen[kind].has(rest)) continue;
        seen[kind].add(rest);
        expect(await normal(code.barcode), `${kind}, resto ${rest}`).toBe(code.barcode);
        expect(await normal(code.line), `${kind}, resto ${rest}`).toBe(code.barcode);
        expect((await dataOf(code.barcode)).line).toBe(code.line);
      }
    }
    expect([seen.boleto.size, seen.utility.size]).toEqual([11, 11]);
  });

  it('boleto: banco, valor e vencimento pelo fator novo; zeros ficam em branco', async () => {
    const due = dayOffset(12);
    expect((await dataOf(boleto({ amount: 1234.56, due, bank: '237' }).barcode)).x)
      .toEqual({ kind: 'boleto', bank: '237', amount: 1234.56, due_date: due, segment: null, company: null });
    expect((await dataOf(boleto({ amount: 0, due: null }).barcode)).x).toMatchObject({ amount: null, due_date: null });
    // Vencido há pouco e parcela longe continuam na janela.
    for (const n of [-400, 3000]) expect((await dataOf(boleto({ amount: 1, due: dayOffset(n) }).barcode)).x.due_date).toBe(dayOffset(n));
  });

  it('conta de consumo: empresa, valor só com o identificador em reais e vencimento quando vem', async () => {
    const due = dayOffset(9);
    const compact = due.replaceAll('-', '');
    expect((await dataOf(utility({ amount: 88.9, company: '0111', free: compact }).barcode)).x)
      .toEqual({ kind: 'utility', bank: null, amount: 88.9, due_date: due, segment: '3', company: '0111' });
    expect((await dataOf(utility({ amount: 88.9, identifier: '7' }).barcode)).x.amount).toBeNull();
    expect((await dataOf(utility({ amount: 5, segment: '6', company: '11222333', free: compact }).barcode)).x)
      .toMatchObject({ company: '11222333', due_date: due, amount: 5 });
    // Número qualquer no lugar da data, ou data que não existe, não vira vencimento.
    for (const free of ['12345678', '20270231', '20990101', '20271301']) {
      expect((await dataOf(utility({ amount: 5, free }).barcode)).x.due_date).toBeNull();
    }
  });
});

describe('leitura na tela', () => {
  it('mostra o título que já usa o código; os dados dele só para quem vê a filial', async () => {
    const code = boleto({ amount: 100, due: dayOffset(5), free: freeField() });
    const other = await userWith(['expenses.manage'], a.branch2);
    await asUser(a.admin.id, async (client) => {
      expect(await read(client, code.line)).toMatchObject({ barcode: code.barcode, line: code.line, amount: 100, due_date: dayOffset(5), used_by: null, suggestion: null });
      const id = await create(client, { installments: [{ dueDate: dayOffset(5), amount: 100, number: 'BOL-1', barcode: code.line }] });
      const [title] = await titles(client, id);
      expect(title.barcode).toBe(code.barcode);
      expect((await read(client, code.barcode)).used_by).toEqual({
        id: title.id, branch_name: a.branch1.name, number: 'BOL-1', due_date: dayOffset(5), amount: 100, status: 'open', supplier_name: 'COMPANHIA DE ENERGIA DO TESTE' });
      await setUser(client, other);
      expect((await read(client, code.barcode)).used_by).toEqual({});
      await setUser(client, b.admin);
      expect((await read(client, code.barcode)).used_by).toBeNull();
    });
  });

  it('conta de consumo sugere o fornecedor e o tipo da última vez, só da mesma empresa', async () => {
    await asUser(a.admin.id, async (client) => {
      const company = String(randomInt(1000, 9999));
      const last = utility({ amount: 100, company, free: '111' });
      expect((await read(client, last.barcode)).suggestion).toBeNull();
      await create(client, { installments: [{ dueDate: dayOffset(5), amount: 100, barcode: last.barcode }] });
      expect((await read(client, utility({ amount: 70, company, free: '222' }).line)).suggestion).toEqual({ supplier_id: supplier.id, type_id: typeId('ENERGIA') });
      expect((await read(client, utility({ amount: 70, company, segment: '4', free: '222' }).line)).suggestion).toBeNull();
    });
  });

  it('código que não confere e quem não pode', async () => {
    await asUser(a.admin.id, async (client) => {
      for (const code of ['123', '', null, '1'.repeat(47)]) await expectCode(client, () => read(client, code), 'FA443');
    });
    await asUser(a.noBranchUser.id, (client) => expectCode(client, () => read(client, boleto({ amount: 1 }).barcode), 'FA002'));
  });
});

describe('lançamento com o código', () => {
  it('cada parcela guarda o dela; repetido no lançamento, no grupo ou inválido é recusado', async () => {
    const [one, two] = [1, 2].map((n) => boleto({ amount: 50, due: dayOffset(n * 5), free: freeField() }));
    const parts = (first, second) => ({ installments: [{ dueDate: dayOffset(5), amount: 50, barcode: first }, { dueDate: dayOffset(10), amount: 50, barcode: second }] });
    await asUser(a.admin.id, async (client) => {
      await expectCode(client, () => create(client, parts(one.barcode, one.line)), 'FA444');
      await expectCode(client, () => create(client, parts(one.barcode, '123')), 'FA443');
      const id = await create(client, parts(one.line, two.barcode));
      expect((await titles(client, id)).map((t) => t.barcode)).toEqual([one.barcode, two.barcode]);
      await expectCode(client, () => create(client, parts(null, two.line)), 'FA444');
      // Sem código (nulo ou em branco) pode repetir à vontade.
      expect((await titles(client, await create(client, parts(null, '  ')))).map((t) => t.barcode)).toEqual([null, null]);
      // Cancelada a despesa, o boleto pode entrar de novo.
      await client.query('SELECT app.cancel_expense($1, $2)', [id, 'Lançada na filial errada']);
      expect((await titles(client, await create(client, parts(one.line, two.line)))).map((t) => t.barcode)).toEqual([one.barcode, two.barcode]);
    });
  });

  /** Transação do dono do banco em nome do administrador: chama o que é de uso interno. */
  const asOwner = async (run) => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await setUser(client, a.admin);
      await run(client);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  };

  it('nem fora das funções entra repetido', async () => {
    await asOwner(async (client) => {
      const code = boleto({ amount: 100, free: freeField() });
      await create(client, { installments: [{ dueDate: dayOffset(5), amount: 100, barcode: code.barcode }] });
      const [other] = await titles(client, await create(client));
      await client.query('SAVEPOINT s');
      await expect(client.query('UPDATE purchase_payable SET barcode = $1 WHERE id = $2', [code.barcode, other.id]))
        .rejects.toMatchObject({ code: '23505', constraint: 'purchase_payable_barcode_key' });
      await client.query('ROLLBACK TO s');
      await expect(client.query('UPDATE purchase_payable SET barcode = $1 WHERE id = $2', ['123', other.id]))
        .rejects.toMatchObject({ code: '23514', constraint: 'purchase_payable_barcode_check' });
    });
  });

  it('valor trocado: o código do valor novo (ou sem valor) fica; o de outro valor sai', async () => {
    await asOwner(async (client) => {
      for (const [codeAmount, stays] of [[130, true], [0, true], [100, false]]) {
        const code = boleto({ amount: codeAmount, due: dayOffset(5), free: freeField() });
        const id = await create(client, { installments: [{ dueDate: dayOffset(5), amount: 100, barcode: code.barcode }] });
        await client.query('SELECT app.apply_expense_amount(e, p, 130, p.due_date) FROM expense e JOIN purchase_payable p ON p.expense_id = e.id WHERE e.id = $1', [id]);
        const [title] = await titles(client, id);
        expect(title.amount).toBe('130.00');
        expect(title.barcode).toBe(stays ? code.barcode : null);
      }
    });
  });
});

describe('código nos títulos já lançados', () => {
  const edit = (client, id, data) => client.query('SELECT app.edit_payable($1, $2::jsonb) AS x', [id, JSON.stringify(data)]).then((r) => r.rows[0].x);
  const row = async (client, id) =>
    (await client.query('SELECT app.payables($1::jsonb) AS x', [JSON.stringify({ status: 'all', supplier: supplier.id })])).rows[0].x.rows.find((r) => r.id === id);

  it('inclui, troca e tira o código na lista, com o histórico; o título baixado também aceita', async () => {
    const [one, two] = [1, 2].map(() => boleto({ amount: 100, due: dayOffset(5), free: freeField() }));
    await asUser(a.admin.id, async (client) => {
      const [title] = await titles(client, await create(client));
      expect(await row(client, title.id)).toMatchObject({ barcode: null, barcode_data: null });
      expect(await edit(client, title.id, { barcode: one.barcode })).toMatchObject({ barcode: one.line, amount: 100 });
      expect(await row(client, title.id)).toMatchObject({
        barcode: one.line, barcode_data: { amount: 100, due_date: dayOffset(5) }, edits: [{ previous_barcode: null, barcode: one.line, previous_amount: 100, amount: 100 }] });
      // Mudar outra coisa não mexe no código.
      await edit(client, title.id, { number: 'BOL 9' });
      expect((await row(client, title.id)).barcode).toBe(one.line);
      await client.query('SELECT app.pay_payable($1, $2::jsonb)', [title.id, JSON.stringify({ paidOn: today, principal: 100, method: 'boleto' })]);
      await edit(client, title.id, { barcode: two.line });
      await edit(client, title.id, { barcode: null });
      const { barcode, edits } = await row(client, title.id);
      expect(barcode).toBeNull();
      expect(edits.map((e) => [e.previous_barcode, e.barcode])).toEqual([[null, one.line], [one.line, one.line], [one.line, two.line], [two.line, null]]);
      // O mesmo código de novo não grava histórico.
      await edit(client, title.id, { barcode: '' });
      expect((await row(client, title.id)).edits).toHaveLength(4);
    });
  });

  it('código que não confere, de outro título e quem não altera títulos são recusados', async () => {
    const code = boleto({ amount: 100, free: freeField() });
    const clerk = await userWith(['expenses.view', 'expenses.manage'], a.branch1);
    await asUser(a.admin.id, async (client) => {
      const [used] = await titles(client, await create(client, { installments: [{ dueDate: dayOffset(5), amount: 100, barcode: code.barcode }] }));
      const [title] = await titles(client, await create(client));
      for (const wrong of ['123', '1'.repeat(47), 'boleto']) await expectCode(client, () => edit(client, title.id, { barcode: wrong }), 'FA443');
      await expectCode(client, () => edit(client, title.id, { barcode: 12 }), 'FA361');
      await client.query('SAVEPOINT s');
      await expect(edit(client, title.id, { barcode: code.line })).rejects.toMatchObject({ code: '23505', constraint: 'purchase_payable_barcode_key' });
      await client.query('ROLLBACK TO s');
      // Título cancelado solta o código.
      await client.query('SELECT app.cancel_expense($1, $2)', [used.expense_id, 'Lançada em duplicidade']);
      expect(await edit(client, title.id, { barcode: code.line })).toMatchObject({ barcode: code.line });
      await setUser(client, clerk);
      await expectCode(client, () => edit(client, title.id, { barcode: null }), 'FA002');
    });
  });

  it('a despesa mostra o código de cada parcela', async () => {
    const code = boleto({ amount: 100, free: freeField() });
    await asUser(a.admin.id, async (client) => {
      const id = await create(client, { amount: 200, installments: [{ dueDate: dayOffset(5), amount: 100, barcode: code.barcode }, { dueDate: dayOffset(5), amount: 100 }] });
      const { rows } = (await client.query('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify({ month: dayOffset(5).slice(0, 7) })])).rows[0].x;
      expect(rows.find((r) => r.id === id).titles.map((t) => t.barcode)).toEqual([code.line, null]);
    });
  });
});
