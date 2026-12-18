import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, postInvoice } from './helpers.mjs';

// Entrada de notas lendo o cadastro de operações: a operação de cada item pelo CFOP (com a conversão
// do CFOP do fornecedor), a escolha à mão e o efeito dos parâmetros no estoque, no custo e no contas a pagar.

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

const cnpj = () => branchCnpj(randomRoot(), 1);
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
const item = (overrides = {}) => ({
  number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode: null, description: 'ITEM DE TESTE', ncm: '30049099',
  cfop: '6102', unit: 'CX', quantity: '2.0000', unitPrice: '10.5', productsValue: '21.00', batches: [], ...overrides,
});
function invoice(overrides = {}) {
  const emitterCnpj = overrides.emitterCnpj ?? cnpj();
  const number = randomInt(1, 999_999_999);
  return {
    accessKey: accessKey(emitterCnpj, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
    purpose: 1, environment: 2, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
    destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DO LANCAMENTO LTDA', state: 'SP' },
    totals: { products: '21.00', invoice: '21.00' },
    items: [item()],
    ...overrides,
  };
}
const XML = '<nfeProc>conteúdo de teste</nfeProc>';
const importInvoice = (client, data) =>
  client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), XML, createHash('sha256').update(XML).digest('hex'),
  ]).then((r) => r.rows[0].id);
const createProduct = (client, data = {}) =>
  client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${randomBytes(4).toString('hex')}`, barcode: gtin(), ...data })])
    .then((r) => r.rows[0].id);
/** Produto com código de barras próprio: a nota com esse cEAN liga sozinha. */
async function product(client, data = {}) {
  const code = gtin();
  const id = await createProduct(client, { barcode: code, ...data });
  return { id, code };
}
/** Nota de um item do produto, com os valores informados. */
const invoiceFor = (client, prod, itemData = {}, invoiceData = {}) =>
  importInvoice(client, invoice({ items: [item({ barcode: prod.code, ...itemData })], ...invoiceData }));
const itemsOf = (client, invoiceId) =>
  client.query('SELECT * FROM purchase_invoice_item WHERE invoice_id = $1 ORDER BY item_number', [invoiceId]).then((r) => r.rows);
const post = (client, id) => postInvoice(client, id);
const reverse = (client, id, reason = 'Produto ligado errado') => client.query('SELECT app.reverse_purchase_invoice($1, $2)', [id, reason]);
const release = (client, itemId, reason = 'Reajuste do fornecedor') => client.query('SELECT app.release_purchase_item_cost($1, $2)', [itemId, reason]);
const setBatches = (client, itemId, batches) => client.query('SELECT app.set_purchase_item_batches($1, $2::jsonb)', [itemId, JSON.stringify(batches)]);
const posting = (client, id) => client.query('SELECT * FROM app.purchase_invoice_posting($1)', [id]).then((r) => r.rows);
const averageCost = (client, productId, branchId = a.branch1.id) =>
  client.query(
    'SELECT average_cost FROM v_product_cost WHERE product_id = $1 AND branch_id = $2 ORDER BY created_at DESC, id DESC LIMIT 1',
    [productId, branchId],
  ).then((r) => r.rows[0]?.average_cost ?? null);
const stockOf = (client, productId, branchId = a.branch1.id) =>
  client.query('SELECT COALESCE(sum(quantity), 0)::text AS q FROM v_stock_balance WHERE product_id = $1 AND branch_id = $2', [productId, branchId])
    .then((r) => r.rows[0].q);
const statusOf = (client, id) => client.query('SELECT status FROM purchase_invoice WHERE id = $1', [id]).then((r) => r.rows[0].status);
const toleranceRule = (client, prod, value) =>
  client.query('SELECT app.create_product_rule($1::jsonb)', [JSON.stringify({ typeCode: 'cost_tolerance', level: 'product', productLookup: prod.code, value })]);
const loss = (client, prod, quantity, batchNumber = null) =>
  client.query('SELECT app.register_stock_loss($1::jsonb)', [JSON.stringify({
    branchId: a.branch1.id, productLookup: prod.code, quantity, reason: 'Quebra', ...(batchNumber ? { batchNumber } : {}),
  })]);
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};

const operations = (client, id) => client.query('SELECT app.purchase_invoice_operations($1) AS x', [id]).then((r) => r.rows[0].x);
const payable = (client, id) => client.query('SELECT app.purchase_payable($1) AS x', [id]).then((r) => r.rows[0].x);
const setOperation = (client, itemId, operationId) => client.query('SELECT app.set_purchase_item_operation($1, $2)', [itemId, operationId]);
const saveOperation = (client, id, data) =>
  client.query('SELECT app.save_fiscal_operation($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const operationOf = (client, kind) =>
  client.query("SELECT id FROM v_fiscal_operation WHERE kind = $1 AND direction = 'entry'", [kind]).then((r) => r.rows[0].id);
/** Liga a bonificação, que nasce inativa. */
const activateBonus = async (client) => {
  const id = await operationOf(client, 'bonus');
  await saveOperation(client, id, { name: 'BONIFICACAO', kind: 'bonus', isActive: true });
  return id;
};
/** Nota com um item comprado (6102, R$ 21,00) e um bonificado (6910, R$ 10,00). */
const mixedInvoice = (client, bought, bonus) =>
  importInvoice(client, invoice({
    totals: { products: '31.00', invoice: '31.00' },
    items: [item({ barcode: bought.code }),
            item({ number: 2, barcode: bonus.code, cfop: '6910', quantity: '5.0000', unitPrice: '2', productsValue: '10.00' })],
  }));

describe('operação dos itens da nota', () => {
  it('acha a operação pelo CFOP convertido; sem conversão ou com a operação inativa, vale como compra', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const other = await product(client);
      const id = await importInvoice(client, invoice({
        totals: { products: '52.00', invoice: '52.00' },
        items: [item({ barcode: prod.code }),
                item({ number: 2, barcode: other.code, cfop: '6949', productsValue: '21.00' }),
                item({ number: 3, barcode: other.code, cfop: '6910', quantity: '5.0000', unitPrice: '2', productsValue: '10.00' })],
      }));
      const purchase = await operationOf(client, 'purchase');
      const view = await operations(client, id);
      expect(view.can_edit).toBe(true);
      expect(view.options.map((o) => o.name)).toEqual(['COMPRA DE MERCADORIA', 'DEVOLUCAO DE VENDA', 'TRANSFERENCIA DE MERCADORIA']);
      expect(view.items[0]).toMatchObject({
        cfop: '6102', entry_cfop: '2102', operation_id: purchase, operation_name: 'COMPRA DE MERCADORIA', manual: false,
        moves_stock: true, generates_finance: true, updates_cost: true });
      // 6949 não tem conversão; 6910 cai na bonificação, que está inativa.
      expect(view.items[1]).toMatchObject({ cfop: '6949', entry_cfop: null, operation_id: null, operation_name: null, generates_finance: true });
      expect(view.items[2]).toMatchObject({ cfop: '6910', entry_cfop: '2910', operation_id: null, moves_stock: true, generates_finance: true, updates_cost: true });
      expect((await payable(client, id))).toMatchObject({ invoice_total: 52, note_total: 52, excluded_total: 0, no_finance: false });

      await post(client, id);
      const rows = await itemsOf(client, id);
      // A operação usada fica gravada no item; quem não tinha, segue sem.
      expect(rows.map((r) => [r.operation_id, r.operation_manual])).toEqual([[purchase, false], [null, false], [null, false]]);
      expect(await stockOf(client, prod.id)).toBe('2.000');
      expect(await stockOf(client, other.id)).toBe('7.000');
      expect((await client.query('SELECT amount FROM purchase_payable WHERE invoice_id = $1 AND deleted_at IS NULL', [id])).rows).toEqual([{ amount: '52.00' }]);
    });
  });

  it('item bonificado entra no estoque, fica fora do contas a pagar e não mexe no custo médio', async () => {
    await asUser(a.admin.id, async (client) => {
      const bonusOp = await activateBonus(client);
      const bought = await product(client);
      const bonus = await product(client);
      // O produto bonificado já tem custo: 2 unidades a R$ 10,50.
      await post(client, await invoiceFor(client, bonus));
      expect(await averageCost(client, bonus.id)).toBe('10.500000');

      const id = await mixedInvoice(client, bought, bonus);
      const view = await operations(client, id);
      expect(view.items[1]).toMatchObject({ operation_id: bonusOp, operation_name: 'BONIFICACAO', moves_stock: true, generates_finance: false, updates_cost: false });
      const pay = await payable(client, id);
      expect(pay).toMatchObject({ invoice_total: 21, note_total: 31, excluded_total: 10, no_finance: false, source: 'suggested' });
      expect(pay.suggestion.map((t) => t.amount)).toEqual([21]);
      expect(pay.items.map((i) => i.item_number)).toEqual([1]);
      // Título acima do que a nota gera: a diferença vai só para o item comprado.
      const preview = (await client.query('SELECT app.purchase_payable_preview($1, 22) AS x', [id])).rows[0].x;
      expect(preview).toMatchObject({ invoice_total: 21, difference: 1 });
      expect(preview.apportionment.map((x) => [x.item_number, x.adjustment])).toEqual([[1, 1]]);

      await post(client, id);
      expect(await stockOf(client, bought.id)).toBe('2.000');
      expect(await stockOf(client, bonus.id)).toBe('7.000');
      expect(await averageCost(client, bought.id)).toBe('10.500000');
      // R$ 2,00 a unidade na nota, mas o custo médio do produto continua o de antes.
      expect(await averageCost(client, bonus.id)).toBe('10.500000');
      expect((await client.query('SELECT amount FROM purchase_payable WHERE invoice_id = $1 AND deleted_at IS NULL', [id])).rows).toEqual([{ amount: '21.00' }]);
      const confirmation = (await client.query('SELECT invoice_total, payable_total FROM purchase_payable_confirmation WHERE invoice_id = $1 AND deleted_at IS NULL', [id])).rows[0];
      expect(confirmation).toEqual({ invoice_total: '21.00', payable_total: '21.00' });
      expect((await itemsOf(client, id)).map((r) => r.operation_id)).toEqual([await operationOf(client, 'purchase'), bonusOp]);
      // Desativar a operação depois não muda a nota lançada.
      await saveOperation(client, bonusOp, { name: 'BONIFICACAO', kind: 'bonus', isActive: false });
      expect((await operations(client, id)).items[1]).toMatchObject({ operation_name: 'BONIFICACAO', generates_finance: false });

      // O estorno devolve o estoque e deixa o custo médio como estava.
      await reverse(client, id);
      expect(await stockOf(client, bonus.id)).toBe('2.000');
      expect(await stockOf(client, bought.id)).toBe('0.000');
      expect(await averageCost(client, bonus.id)).toBe('10.500000');
    });
  });

  it('produto sem custo nenhum fica com o custo da nota, mesmo em operação que não atualiza custo', async () => {
    await asUser(a.admin.id, async (client) => {
      await activateBonus(client);
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { cfop: '5910' });
      await post(client, id);
      expect(await stockOf(client, prod.id)).toBe('2.000');
      expect(await averageCost(client, prod.id)).toBe('10.500000');
    });
  });

  it('nota só de bonificação é lançada sem título; nota com financeiro não aceita lista vazia', async () => {
    await asUser(a.admin.id, async (client) => {
      await activateBonus(client);
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { cfop: '5910' });
      const pay = await payable(client, id);
      expect(pay).toMatchObject({ invoice_total: 0, note_total: 21, excluded_total: 21, no_finance: true, suggestion: [], items: [] });
      await post(client, id);
      expect(await statusOf(client, id)).toBe('posted');
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_payable WHERE invoice_id = $1', [id])).rows[0].n).toBe(0);
      expect((await payable(client, id)).confirmed).toMatchObject({ payable_total: 0, invoice_total: 0, difference: 0, titles: [] });

      const paid = await invoiceFor(client, await product(client));
      await client.query('SAVEPOINT c');
      await postInvoice(client, paid).catch(() => {});
      await client.query('ROLLBACK TO c');
      await expectCode(client, () => client.query("SELECT app.confirm_purchase_payable($1, '[]'::jsonb)", [paid]), 'FA633');
    });
  });

  it('escolha à mão: operação que não movimenta estoque, volta para a automática e fica na auditoria', async () => {
    await asUser(a.admin.id, async (client) => {
      const consumption = await saveOperation(client, null, {
        name: 'Uso e consumo', direction: 'entry', kind: 'consumption', movesStock: false, generatesFinance: true, cfops: ['1556', '2556'] });
      const exit = await client.query("SELECT id FROM v_fiscal_operation WHERE kind = 'sale'").then((r) => r.rows[0].id);
      const inactive = await operationOf(client, 'bonus');
      const prod = await product(client);
      const id = await invoiceFor(client, prod);
      const [it] = await itemsOf(client, id);

      await expectCode(client, () => setOperation(client, it.id, exit), 'FA328');
      await expectCode(client, () => setOperation(client, it.id, inactive), 'FA328');
      await expectCode(client, () => setOperation(client, it.id, '019a0000-0000-7000-8000-00000000ffff'), 'FA328');
      await expectCode(client, () => setOperation(client, '019a0000-0000-7000-8000-00000000ffff', consumption), 'FA006');

      await setOperation(client, it.id, consumption);
      await setOperation(client, it.id, consumption);
      expect((await operations(client, id)).items[0]).toMatchObject({ operation_id: consumption, manual: true, moves_stock: false, generates_finance: true });
      await setOperation(client, it.id, null);
      expect((await operations(client, id)).items[0]).toMatchObject({ operation_name: 'COMPRA DE MERCADORIA', manual: false, moves_stock: true });
      await setOperation(client, it.id, consumption);
      const audit = (await client.query("SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'item_operation_changed' ORDER BY id", [id])).rows;
      expect(audit.map((r) => r.detail.operation)).toEqual(['USO E CONSUMO', null, 'USO E CONSUMO']);
      expect(audit[0].detail).toMatchObject({ item_id: it.id, item_number: 1 });

      await post(client, id);
      // Gera o título e o custo, mas o estoque não muda.
      expect(await stockOf(client, prod.id)).toBe('0');
      expect((await client.query('SELECT count(*)::int AS n FROM v_stock_movement WHERE purchase_invoice_item_id = $1', [it.id])).rows[0].n).toBe(0);
      expect(await averageCost(client, prod.id)).toBe('10.500000');
      expect((await client.query('SELECT amount FROM purchase_payable WHERE invoice_id = $1 AND deleted_at IS NULL', [id])).rows).toEqual([{ amount: '21.00' }]);
      expect((await itemsOf(client, id))[0]).toMatchObject({ operation_id: consumption, operation_manual: true });
      // Depois do lançamento a operação não muda mais.
      expect((await operations(client, id)).can_edit).toBe(false);
      await expectCode(client, () => setOperation(client, it.id, null), 'FA327');
      await reverse(client, id);
      expect(await stockOf(client, prod.id)).toBe('0');
    });
  });

  it('outro grupo não vê nem altera a operação dos itens', async () => {
    let id;
    let itemId;
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      const prod = await product(client);
      id = await invoiceFor(client, prod);
      [{ id: itemId }] = await itemsOf(client, id);
      await client.query('COMMIT');
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
    await asUser(b.admin.id, async (other) => {
      await expectCode(other, () => operations(other, id), 'FA006');
      await expectCode(other, () => setOperation(other, itemId, null), 'FA006');
    });
  });
});

describe('conversão do CFOP do fornecedor', () => {
  const save = (client, supplier, entry) => client.query('SELECT app.save_cfop_entry_map($1, $2)', [supplier, entry]);
  const map = (client) => client.query('SELECT app.fiscal_operations() AS x').then((r) => r.rows[0].x.entry_map);

  it('o grupo nasce com as conversões comuns; grava, troca e tira sem apagar linha', async () => {
    await asUser(a.admin.id, async (client) => {
      const initial = await map(client);
      expect(initial).toHaveLength(12);
      expect(initial).toContainEqual({ supplier_cfop: '5405', entry_cfop: '1403' });
      expect(initial).toContainEqual({ supplier_cfop: '6910', entry_cfop: '2910' });

      await save(client, '6949', '2949');
      await save(client, '6949', '2949');
      expect(await map(client)).toContainEqual({ supplier_cfop: '6949', entry_cfop: '2949' });
      await save(client, '6949', '2102');
      expect((await map(client)).filter((m) => m.supplier_cfop === '6949')).toEqual([{ supplier_cfop: '6949', entry_cfop: '2102' }]);
      // Com a conversão, o item da nota passa a ter operação.
      const id = await invoiceFor(client, await product(client), { cfop: '6949' });
      expect((await operations(client, id)).items[0]).toMatchObject({ entry_cfop: '2102', operation_name: 'COMPRA DE MERCADORIA' });
      await save(client, '6949', null);
      expect((await map(client)).some((m) => m.supplier_cfop === '6949')).toBe(false);
      expect((await operations(client, id)).items[0]).toMatchObject({ entry_cfop: null, operation_id: null });
      const lines = (await client.query("SELECT entry_cfop, deleted_at IS NULL AS live FROM fiscal_cfop_entry_map WHERE supplier_cfop = '6949' ORDER BY id")).rows;
      expect(lines).toEqual([{ entry_cfop: '2949', live: false }, { entry_cfop: '2102', live: false }]);

      await expectCode(client, () => save(client, '1102', '1102'), 'FA329');
      await expectCode(client, () => save(client, '5102', '5102'), 'FA329');
      await expectCode(client, () => save(client, '510', '1102'), 'FA329');
      await expectCode(client, () => save(client, null, '1102'), 'FA329');
    });
  });
});
