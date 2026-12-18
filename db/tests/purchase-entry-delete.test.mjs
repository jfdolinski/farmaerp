import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import {
  asOwner, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser, submitFullCount,
} from './helpers.mjs';

// Manutenção de notas: excluir a entrada da nota lançada. Desfaz estoque e custo, mantém os preços,
// exclui os títulos sem baixa, mantém os com baixa e devolve esses títulos à nota quando ela chega de
// novo (sem duplicar o contas a pagar nem mexer no custo).

let a;
let today;
let deleter;
let manager;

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

/** Dados de uma nota de R$ 100 (10 unidades do produto a R$ 10). A mesma chave serve para importar de novo. */
function noteData(barcode) {
  const emitter = branchCnpj(randomRoot(), 1);
  const number = randomInt(1, 999_999_999);
  return {
    accessKey: accessKey(emitter, number), series: 1, number, issuedAt: `${today}T08:00:00-03:00`, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: `${today}T08:00:05-03:00`, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DA EXCLUSAO LTDA', state: 'SP' },
    totals: { products: '100.00', invoice: '100.00' },
    items: [{ number: 1, supplierCode: `E${tag()}`, barcode, description: 'ITEM DA EXCLUSAO', ncm: '30049099', cfop: '6102', unit: 'UN',
              quantity: '10.0000', unitPrice: '10', productsValue: '100.00', batches: [] }],
  };
}
const importNote = (client, data) => {
  const xml = `<nfeProc>exclusao ${data.accessKey}</nfeProc>`;
  return client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), xml, createHash('sha256').update(xml).digest('hex'),
  ]).then((r) => r.rows[0].id);
};
const confirm = async (client, id, titles = null) => {
  await submitFullCount(client, id);
  return client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb) AS r', [id, titles === null ? null : JSON.stringify(titles)])
    .then((r) => r.rows[0].r);
};
const createProduct = async (client) => {
  const barcode = gtin();
  const id = (await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto exclusão ${tag()}`, barcode })]))
    .rows[0].id;
  return { id, barcode };
};
const titlesOf = (client, invoiceId) =>
  client.query('SELECT * FROM purchase_payable WHERE invoice_id = $1 AND deleted_at IS NULL ORDER BY line', [invoiceId]).then((r) => r.rows);
const pay = (client, id, data) => client.query('SELECT app.pay_payable($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const remove = (client, id, reason = 'Nota lançada na filial errada') =>
  client.query('SELECT app.delete_purchase_entry($1, $2) AS r', [id, reason]).then((r) => r.rows[0].r);
const preview = (client, id) => client.query('SELECT app.purchase_entry_delete_preview($1) AS p', [id]).then((r) => r.rows[0].p);
const payableScreen = (client, id) => client.query('SELECT app.purchase_payable($1) AS p', [id]).then((r) => r.rows[0].p);
const stockOf = (client, productId) =>
  client.query('SELECT COALESCE(sum(quantity), 0)::text AS q FROM v_stock_balance WHERE product_id = $1 AND branch_id = $2', [productId, a.branch1.id])
    .then((r) => r.rows[0].q);
const averageCost = (client, productId) =>
  client.query(
    'SELECT average_cost FROM v_product_cost WHERE product_id = $1 AND branch_id = $2 ORDER BY created_at DESC, id DESC LIMIT 1',
    [productId, a.branch1.id],
  ).then((r) => r.rows[0]?.average_cost ?? null);
const entryCosts = (client, invoiceId) =>
  client.query(
    `SELECT c.entry_cost FROM product_cost c JOIN purchase_invoice_item it ON it.id = c.purchase_invoice_item_id
      WHERE it.invoice_id = $1 AND c.reversal_of IS NULL ORDER BY c.id`, [invoiceId],
  ).then((r) => r.rows.map((row) => row.entry_cost));
const priceAt = (client, productId) =>
  client.query('SELECT app.effective_price_at($1, $2, now()) AS p', [productId, a.branch1.id]).then((r) => Number(r.rows[0].p));
const auditKinds = (client, invoiceId) =>
  client.query('SELECT kind, detail FROM purchase_invoice_audit WHERE invoice_id = $1 ORDER BY created_at, id', [invoiceId]).then((r) => r.rows);

beforeAll(async () => {
  ({ a } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  const newUser = async (name) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    return user;
  };
  // O Gerente padrão lança notas, mas não exclui a entrada: a permissão é dada num perfil à parte.
  manager = await newUser('Gerente sem exclusão');
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  deleter = await newUser('Gerente com exclusão');
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [deleter.id, a.managerRole.id, a.branch1.id]);
  const { rows: [role] } = await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, 'Exclui entrada') RETURNING *", [a.group.id]);
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'purchases.delete'", [role.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [deleter.id, role.id, a.branch1.id]);
});
afterAll(closePools);

describe('excluir a entrada da nota', () => {
  it('nenhum perfil padrão recebe a permissão', async () => {
    const { rows } = await ownerPool.query(
      `SELECT r.name FROM role_permission rp JOIN role r ON r.id = rp.role_id JOIN permission p ON p.id = rp.permission_id
        WHERE p.code = 'purchases.delete' AND r.economic_group_id = $1 AND r.name <> 'EXCLUI ENTRADA' AND rp.deleted_at IS NULL`, [a.group.id],
    );
    expect(rows).toEqual([]);
  });

  it('desfaz estoque e custo, mantém o preço, exclui o título aberto e mantém o com baixa parcial', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await createProduct(client);
      // Entrada anterior: 10 a R$ 5,00.
      const before = await importNote(client, { ...noteData(prod.barcode), totals: { products: '50.00', invoice: '50.00' },
        items: [{ ...noteData(prod.barcode).items[0], productsValue: '50.00', unitPrice: '5' }] });
      await confirm(client, before);
      const id = await importNote(client, noteData(prod.barcode));
      await confirm(client, id, [{ number: '001', due_date: dayOffset(-5), amount: 60 }, { number: '002', due_date: dayOffset(10), amount: 40 }]);
      expect(await stockOf(client, prod.id)).toBe('20.000');
      expect(await averageCost(client, prod.id)).toBe('7.500000');
      await client.query('SELECT app.set_product_price($1, NULL, $2, $3)', [prod.id, 19.9, 'Tabela']);
      const [first, second] = await titlesOf(client, id);
      await pay(client, first.id, { paidOn: today, principal: 5, method: 'pix' });

      // Sem a permissão, sem motivo.
      await setUser(client, manager.id);
      await expectCode(client, () => remove(client, id), 'FA002');
      expect(await preview(client, id)).toMatchObject({ can_delete: false, has_return: false });
      await setUser(client, deleter.id);
      await expectCode(client, () => remove(client, id, '  '), 'FA302');
      expect(await preview(client, id)).toMatchObject({
        can_delete: true, has_return: false, items: 1, open_titles: 1, open_total: 40,
        kept_titles: [{ line: 1, number: '001', amount: 60, paid: 5, status: 'partial' }],
      });

      expect(await remove(client, id)).toEqual({ removed_titles: 1, kept_titles: 1 });
      expect(await stockOf(client, prod.id)).toBe('10.000');
      expect(await averageCost(client, prod.id)).toBe('5.000000');
      expect(await priceAt(client, prod.id)).toBe(19.9);
      const { rows: [gone] } = await client.query('SELECT status, deleted_at, discard_reason FROM purchase_invoice WHERE id = $1', [id]);
      expect(gone).toMatchObject({ status: 'review', discard_reason: 'NOTA LANÇADA NA FILIAL ERRADA' });
      expect(gone.deleted_at).not.toBeNull();
      // O aberto saiu; o com baixa ficou inteiro, guardando a chave.
      expect((await client.query('SELECT deleted_at FROM purchase_payable WHERE id = $1', [second.id])).rows[0].deleted_at).not.toBeNull();
      const kept = (await client.query('SELECT * FROM purchase_payable WHERE id = $1', [first.id])).rows[0];
      expect(kept).toMatchObject({ deleted_at: null, status: 'partial', paid_principal: '5.00', invoice_id: id });
      expect(kept.kept_access_key).toMatch(/^\d{44}$/);
      // Continua no contas a pagar.
      const listed = (await client.query("SELECT app.payables('{\"status\": \"all\"}'::jsonb) AS x")).rows[0].x.rows.map((row) => row.id);
      expect(listed).toContain(first.id);
      expect(listed).not.toContain(second.id);
      expect((await auditKinds(client, id)).filter((row) => row.kind === 'entry_deleted' || row.kind === 'discarded')).toEqual([{
        kind: 'entry_deleted', detail: { reason: 'Nota lançada na filial errada', removed_titles: 1, kept_titles: 1, kept_paid: 5 },
      }]);
      // Já excluída: some da manutenção.
      await expectCode(client, () => remove(client, id), 'FA006');
    });
  });

  it('a nota importada de novo recupera o título com baixa e o contas a pagar fica só com o restante', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await createProduct(client);
      const data = noteData(prod.barcode);
      const id = await importNote(client, data);
      await confirm(client, id, [{ number: '001', due_date: dayOffset(-5), amount: 60 }, { number: '002', due_date: dayOffset(10), amount: 40 }]);
      const firstCosts = await entryCosts(client, id);
      const [first] = await titlesOf(client, id);
      await pay(client, first.id, { paidOn: today, principal: 60, method: 'boleto' });
      await remove(client, id);
      expect(await stockOf(client, prod.id)).toBe('0.000');

      const again = await importNote(client, data);
      expect(again).not.toBe(id);
      const recovered = (await client.query('SELECT * FROM purchase_payable WHERE id = $1', [first.id])).rows[0];
      expect(recovered).toMatchObject({ invoice_id: again, recovered_from_invoice_id: id, status: 'paid' });
      expect((await auditKinds(client, again)).filter((row) => row.kind === 'payables_recovered')).toEqual([
        { kind: 'payables_recovered', detail: { titles: 1, amount: 60 } },
      ]);
      const screen = await payableScreen(client, again);
      expect(screen.recovered).toMatchObject([{ line: 1, number: '001', amount: 60, paid: 60, status: 'paid' }]);
      expect(screen.recovered_total).toBe(60);
      // Sem duplicatas no XML: sugere só o que falta.
      expect(screen.suggestion).toEqual([{ number: null, due_date: today, amount: 40 }]);

      await confirm(client, again);
      const titles = await titlesOf(client, again);
      expect(titles.map((t) => [t.line, t.amount, t.status, t.kept_access_key])).toEqual([[1, '60.00', 'paid', null], [2, '40.00', 'open', null]]);
      expect(titles.map((t) => t.confirmation_id)).toEqual([titles[0].confirmation_id, titles[0].confirmation_id]);
      // O total bate com a nota: nada rateado no custo, a entrada com o mesmo custo da primeira.
      const { rows: items } = await client.query('SELECT cost_adjustment FROM purchase_invoice_item WHERE invoice_id = $1', [again]);
      expect(items.map((it) => it.cost_adjustment)).toEqual(['0.00']);
      expect(await entryCosts(client, again)).toEqual(firstCosts);
      expect(await stockOf(client, prod.id)).toBe('10.000');
      expect((await payableScreen(client, again)).confirmed).toMatchObject({ payable_total: 100, difference: 0 });
      // Uma confirmação só, com os dois títulos.
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_payable_confirmation WHERE invoice_id = $1 AND deleted_at IS NULL', [again])).rows[0].n)
        .toBe(1);
    });
  });

  it('título pago inteiro: a nota volta sem título novo', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await createProduct(client);
      const data = noteData(prod.barcode);
      const id = await importNote(client, data);
      await confirm(client, id, [{ due_date: dayOffset(-5), amount: 100 }]);
      const [only] = await titlesOf(client, id);
      await pay(client, only.id, { paidOn: today, principal: 100, method: 'pix' });
      expect(await remove(client, id)).toEqual({ removed_titles: 0, kept_titles: 1 });

      const again = await importNote(client, data);
      expect((await payableScreen(client, again)).suggestion).toEqual([]);
      await confirm(client, again);
      expect((await titlesOf(client, again)).map((t) => [t.id, t.status])).toEqual([[only.id, 'paid']]);
      expect((await client.query('SELECT status FROM purchase_invoice WHERE id = $1', [again])).rows[0].status).toBe('posted');
    });
  });

  it('com duplicatas no XML, a sugestão tira as que o título recuperado já cobre', async () => {
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const prod = await createProduct(client);
      const data = noteData(prod.barcode);
      const id = await importNote(client, data);
      await confirm(client, id, [{ number: '001', due_date: dayOffset(-5), amount: 60 }, { number: '002', due_date: dayOffset(10), amount: 40 }]);
      const [first] = await titlesOf(client, id);
      await pay(client, first.id, { paidOn: today, principal: 10, method: 'pix' });
      await remove(client, id);

      const again = await importNote(client, data);
      // As duplicatas que o XML traria (lidas pela rotina do conteúdo).
      await client.query(
        `INSERT INTO purchase_invoice_installment (economic_group_id, branch_id, invoice_id, line, number, due_date, amount)
         VALUES ($1, $2, $3, 1, '001', $4, 60), ($1, $2, $3, 2, '002', $5, 40)`,
        [a.group.id, a.branch1.id, again, dayOffset(-5), dayOffset(10)],
      );
      const screen = await payableScreen(client, again);
      expect(screen.source).toBe('xml');
      expect(screen.suggestion).toEqual([{ number: '002', due_date: dayOffset(10), amount: 40 }]);
      await confirm(client, again);
      expect((await titlesOf(client, again)).map((t) => [t.line, t.number, t.amount, t.status])).toEqual([
        [1, '001', '60.00', 'partial'], [2, '002', '40.00', 'open'],
      ]);
      // Fora da recuperação, o título não troca de nota.
      const [, fresh] = await titlesOf(client, again);
      await expectCode(client, () => client.query('UPDATE purchase_payable SET invoice_id = $2 WHERE id = $1', [fresh.id, id]), 'FA104');
    });
  });

  it('contas a pagar ajustado à mão: a sugestão é a diferença; a nota descartada e importada de novo ainda recupera', async () => {
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const prod = await createProduct(client);
      const data = noteData(prod.barcode);
      const id = await importNote(client, data);
      // As duplicatas do XML eram 50 + 50, mas a confirmação foi um título só de 100, já pago em parte.
      await client.query(
        `INSERT INTO purchase_invoice_installment (economic_group_id, branch_id, invoice_id, line, number, due_date, amount)
         VALUES ($1, $2, $3, 1, '001', $4, 50), ($1, $2, $3, 2, '002', $5, 50)`,
        [a.group.id, a.branch1.id, id, dayOffset(-5), dayOffset(10)],
      );
      await confirm(client, id, [{ number: 'UNICO', due_date: dayOffset(-5), amount: 100 }]);
      const [only] = await titlesOf(client, id);
      await pay(client, only.id, { paidOn: today, principal: 30, method: 'pix' });
      await remove(client, id);

      // Importada de novo e descartada antes de lançar: o título continua esperando a nota.
      const second = await importNote(client, data);
      expect((await client.query('SELECT invoice_id FROM purchase_payable WHERE id = $1', [only.id])).rows[0].invoice_id).toBe(second);
      await client.query('SELECT app.discard_purchase_invoice($1, $2)', [second, 'Importada por engano']);
      const third = await importNote(client, data);
      expect((await client.query('SELECT invoice_id, kept_access_key FROM purchase_payable WHERE id = $1', [only.id])).rows[0])
        .toEqual({ invoice_id: third, kept_access_key: data.accessKey });
      await client.query(
        `INSERT INTO purchase_invoice_installment (economic_group_id, branch_id, invoice_id, line, number, due_date, amount)
         VALUES ($1, $2, $3, 1, '001', $4, 50), ($1, $2, $3, 2, '002', $5, 50)`,
        [a.group.id, a.branch1.id, third, dayOffset(-5), dayOffset(10)],
      );
      // Nenhuma duplicata bate com o título recuperado, e elas somariam o dobro: nada a sugerir.
      expect((await payableScreen(client, third)).suggestion).toEqual([]);
      await confirm(client, third);
      expect((await titlesOf(client, third)).map((t) => [t.id, t.amount])).toEqual([[only.id, '100.00']]);
      const { rows: items } = await client.query('SELECT cost_adjustment FROM purchase_invoice_item WHERE invoice_id = $1', [third]);
      expect(items.map((it) => it.cost_adjustment)).toEqual(['0.00']);
    });
  });

  it('agendamento de preço é cancelado; preço aplicado fica com a decisão', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await createProduct(client);
      const other = await createProduct(client);
      const data = noteData(prod.barcode);
      data.items.push({ ...data.items[0], number: 2, supplierCode: `E${tag()}`, barcode: other.barcode, productsValue: '0.00', quantity: '1.0000', unitPrice: '0' });
      data.items[1].productsValue = '10.00';
      data.items[1].unitPrice = '10';
      data.totals = { products: '110.00', invoice: '110.00' };
      const id = await importNote(client, data);
      await confirm(client, id);
      const decide = (items, schedule = null) =>
        client.query('SELECT app.apply_purchase_prices($1, $2::jsonb, $3::date) AS r', [id, JSON.stringify(items), schedule]).then((r) => r.rows[0].r);
      await decide([{ product_id: prod.id, price: 25 }]);
      await decide([{ product_id: other.id, price: 30 }], dayOffset(3));
      expect(await priceAt(client, prod.id)).toBe(25);
      expect(await preview(client, id)).toMatchObject({ scheduled_prices: 1 });

      await remove(client, id);
      expect(await priceAt(client, prod.id)).toBe(25);
      const { rows } = await client.query(
        'SELECT product_id, status, deleted_at IS NULL AS alive FROM purchase_price_decision WHERE invoice_id = $1 ORDER BY status', [id],
      );
      expect(rows).toEqual([
        { product_id: prod.id, status: 'applied', alive: true },
        { product_id: other.id, status: 'scheduled', alive: false },
      ]);
    });
  });

  it('nota com devolução ao fornecedor não é excluída; nota fora do lançamento também não', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await createProduct(client);
      const id = await importNote(client, noteData(prod.barcode));
      await confirm(client, id);
      const { rows: [item] } = await client.query('SELECT id FROM purchase_invoice_item WHERE invoice_id = $1', [id]);
      await client.query('SELECT app.return_purchase_items($1, $2::jsonb, $3)', [id, JSON.stringify([{ itemId: item.id, quantity: 2 }]), 'Avaria']);
      expect(await preview(client, id)).toMatchObject({ has_return: true, can_delete: false });
      await expectCode(client, () => remove(client, id), 'FA347');

      const review = await importNote(client, noteData(prod.barcode));
      await expectCode(client, () => remove(client, review), 'FA939');
    });
  });
});
