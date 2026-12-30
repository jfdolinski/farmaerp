import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import {
  appPool, asOwner, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, postInvoice, setUser, submitFullCount } from './helpers.mjs';

let a;
let b;
let manager;
let buyer;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // A loja referência é outra: as filiais 1 e 2 podem ter preço próprio.
  await ownerPool.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, a.branchFree.id]);
  const newUser = async (name) => (await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name],
  )).rows[0];
  manager = await newUser('Gerente lançamento');
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [manager.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  // Comprador: confere a nota, mas não lança nem vê custo de outra filial.
  const { rows: [role] } = await ownerPool.query(
    `INSERT INTO role (economic_group_id, name) VALUES ($1, 'Comprador') RETURNING *`, [a.group.id],
  );
  await ownerPool.query(
    `INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('purchases.view', 'purchases.manage')`,
    [role.id],
  );
  buyer = await newUser('Comprador lançamento');
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [buyer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [buyer.id, role.id, a.branch1.id]);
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

describe('lançamento', () => {
  it('põe no estoque pela quantidade vezes o fracionamento, com custo de todos os valores do item', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 10 });
      const id = await invoiceFor(client, prod, {
        discount: '1.00', freight: '1.00', insurance: '0.50', other: '0.50', ipi: '0.30', st: '1.50', fcpSt: '0.20',
      });
      const [it] = await itemsOf(client, id);
      expect(it.match_source).toBe('barcode');
      const [before] = await posting(client, id);
      expect(before).toMatchObject({ stock_quantity: '20.000', unit_cost: '1.200000', average_cost: null, cost_status: 'first_entry', batch_status: 'not_required' });

      await post(client, id);
      expect(await statusOf(client, id)).toBe('posted');
      expect(await stockOf(client, prod.id)).toBe('20.000');
      expect(await averageCost(client, prod.id)).toBe('1.200000');
      const { rows: movements } = await client.query('SELECT * FROM v_stock_movement WHERE purchase_invoice_item_id = $1', [it.id]);
      expect(movements).toHaveLength(1);
      expect(movements[0]).toMatchObject({ movement_type: 'invoice', quantity: '20.000', batch_id: null });
      expect(movements[0].reason).toMatch(/^NOTA \d+ SÉRIE 1 DE DISTRIBUIDORA DO LANCAMENTO LTDA$/);
      const { rows: events } = await client.query('SELECT kind, user_id, reason FROM v_purchase_invoice_event WHERE invoice_id = $1', [id]);
      expect(events).toEqual([{ kind: 'posted', user_id: a.admin.id, reason: null }]);

      const [after] = await posting(client, id);
      expect(after).toMatchObject({ cost_status: 'posted', unit_cost: '1.200000', average_cost: null, new_average_cost: '1.200000', stock_quantity: '20.000' });
    });
  });

  it('fracionamento da relação com o fornecedor vale sobre o do produto', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 10 });
      const supplierCode = `R-${randomBytes(3).toString('hex')}`;
      const emitterCnpj = cnpj();
      const supplierId = (await client.query('SELECT app.create_supplier($1::jsonb) AS id', [JSON.stringify({ cnpj: emitterCnpj, legalName: 'Fornecedor fração' })])).rows[0].id;
      await client.query('SELECT app.add_product_supplier($1, $2::jsonb)', [prod.id, JSON.stringify({ supplierId, supplierCode, fractionQuantity: 5 })]);
      const id = await importInvoice(client, invoice({ emitterCnpj, items: [item({ supplierCode, barcode: prod.code })] }));
      await post(client, id);
      expect(await stockOf(client, prod.id)).toBe('10.000');
      expect(await averageCost(client, prod.id)).toBe('2.100000');
    });
  });

  it('média móvel sobre o saldo da filial; sem saldo, vale o custo da entrada', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      await post(client, await invoiceFor(client, prod, { quantity: '30', productsValue: '600.00' }));
      // (10 × 10 + 30 × 20) ÷ 40
      expect(await averageCost(client, prod.id)).toBe('17.500000');
      const { rows: [last] } = await client.query(
        'SELECT previous_cost, stock_before, entry_quantity, entry_cost FROM v_product_cost WHERE product_id = $1 ORDER BY id DESC LIMIT 1', [prod.id],
      );
      expect(last).toEqual({ previous_cost: '10.000000', stock_before: '10.000', entry_quantity: '30.000', entry_cost: '20.000000' });

      await loss(client, prod, 40);
      await post(client, await invoiceFor(client, prod, { quantity: '5', productsValue: '150.00' }));
      expect(await averageCost(client, prod.id)).toBe('30.000000');
    });
  });

  it('o saldo de outra filial não entra na média', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '500.00' }, { destCnpj: a.branch2.cnpj }));
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '300.00' }));
      // (10 × 10 + 10 × 30) ÷ 20: o custo e o saldo da outra filial ficam de fora.
      expect(await averageCost(client, prod.id)).toBe('20.000000');
      expect(await averageCost(client, prod.id, a.branch2.id)).toBe('50.000000');
    });
  });

  it('bonificação entra pelo valor líquido e baixa a média', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      await post(client, await invoiceFor(client, prod, { cfop: '6910', quantity: '10', productsValue: '100.00', discount: '100.00' }));
      expect(await averageCost(client, prod.id)).toBe('5.000000');
      // Desconto maior que o valor não vira custo negativo.
      const id = await invoiceFor(client, prod, { quantity: '20', productsValue: '10.00', discount: '15.00' });
      expect((await posting(client, id))[0].unit_cost).toBe('0.000000');
      await post(client, id);
      expect(await averageCost(client, prod.id)).toBe('2.500000');
    });
  });

  it('mesmo produto em dois itens da nota soma na ordem dos itens', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await importInvoice(client, invoice({ items: [
        item({ number: 1, barcode: prod.code, quantity: '10', productsValue: '100.00' }),
        item({ number: 2, barcode: prod.code, quantity: '10', productsValue: '300.00' }),
      ] }));
      await post(client, id);
      expect(await stockOf(client, prod.id)).toBe('20.000');
      expect(await averageCost(client, prod.id)).toBe('20.000000');
    });
  });

  it('item sem produto barra a nota inteira', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await importInvoice(client, invoice({ items: [item({ number: 1, barcode: prod.code }), item({ number: 2 })] }));
      await expectCode(client, () => post(client, id), 'FA934');
      expect(await statusOf(client, id)).toBe('review');
      expect(await stockOf(client, prod.id)).toBe('0');
      expect((await client.query('SELECT 1 FROM product_cost WHERE product_id = $1', [prod.id])).rows).toEqual([]);
    });
  });

  it('nota lançada não se lança de novo, não se confere e não se descarta', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const other = await product(client);
      const id = await invoiceFor(client, prod);
      await post(client, id);
      const [it] = await itemsOf(client, id);
      await expectCode(client, () => post(client, id), 'FA938');
      await expectCode(client, () => client.query('SELECT app.link_purchase_item($1, $2)', [it.id, other.id]), 'FA932');
      await expectCode(client, () => setBatches(client, it.id, []), 'FA932');
      await expectCode(client, () => client.query('SELECT app.discard_purchase_invoice($1, $2)', [id, 'errada']), 'FA940');
    });
  });

  it('nota fora do estoque não se lança', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, {}, { purpose: 4 });
      await expectCode(client, () => post(client, id), 'FA938');
    });
  });
});

describe('trava de custo', () => {
  it('sem regra de tolerância, só avisa', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' }));
      const id = await invoiceFor(client, prod, { quantity: '1', productsValue: '50.00' });
      const [row] = await posting(client, id);
      expect(row).toMatchObject({ cost_status: 'no_rule', average_cost: '10.000000', unit_cost: '50.000000', difference_percent: '400.00', tolerance: null });
      await post(client, id);
    });
  });

  it('acima da tolerância trava; no limite passa', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await toleranceRule(client, prod, 10);
      await post(client, await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' }));
      const limit = await invoiceFor(client, prod, { quantity: '1', productsValue: '11.00' });
      expect((await posting(client, limit))[0]).toMatchObject({ cost_status: 'ok', tolerance: '10.0000' });
      const above = await invoiceFor(client, prod, { quantity: '1', productsValue: '11.01' });
      expect((await posting(client, above))[0]).toMatchObject({ cost_status: 'locked', difference_percent: '10.10' });
      await expectCode(client, () => post(client, above), 'FA935');
      await post(client, limit);
    });
  });

  it('a primeira entrada não trava, mesmo com regra', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await toleranceRule(client, prod, 0);
      const id = await invoiceFor(client, prod);
      expect((await posting(client, id))[0].cost_status).toBe('first_entry');
      await post(client, id);
    });
  });

  it('liberação exige a permissão, o motivo e a trava; vale para o produto e o custo daquela hora', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const other = await product(client);
      await toleranceRule(client, prod, 5);
      await post(client, await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' }));
      const fine = await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' });
      const [fineItem] = await itemsOf(client, fine);
      await expectCode(client, () => release(client, fineItem.id), 'FA941');

      const id = await invoiceFor(client, prod, { quantity: '1', productsValue: '20.00' });
      const [it] = await itemsOf(client, id);
      await expectCode(client, () => release(client, it.id, ' '), 'FA302');
      await release(client, it.id);
      const [row] = await posting(client, id);
      expect(row.cost_status).toBe('released');
      expect(row.release).toMatchObject({ reason: 'Reajuste do fornecedor', releasedBy: a.admin.name, entryCost: 20, averageCost: 10, tolerance: 5 });
      await expectCode(client, () => release(client, it.id), 'FA941');

      // Trocar o produto e voltar: a liberação era do produto, mas a do outro produto não serve.
      await client.query('SELECT app.link_purchase_item($1, $2)', [it.id, other.id]);
      expect((await posting(client, id))[0].cost_status).toBe('first_entry');
      // O outro produto, com o mesmo custo médio e a mesma tolerância, continua travado: a liberação era do primeiro.
      await toleranceRule(client, other, 5);
      await post(client, await invoiceFor(client, other, { quantity: '1', productsValue: '10.00' }));
      expect((await posting(client, id))[0].cost_status).toBe('locked');
      await client.query('SELECT app.link_purchase_item($1, $2)', [it.id, prod.id]);
      expect((await posting(client, id))[0].cost_status).toBe('released');
      await post(client, id);
      expect(await averageCost(client, prod.id)).toBe('15.000000');
      // Nota lançada não recebe liberação, mesmo com o custo ainda acima do médio novo.
      await expectCode(client, () => release(client, it.id), 'FA932');
    });
  });

  it('custo diferente do liberado trava de novo', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await toleranceRule(client, prod, 5);
      await post(client, await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' }));
      const id = await invoiceFor(client, prod, { quantity: '1', productsValue: '30.00' });
      const [it] = await itemsOf(client, id);
      await release(client, it.id);
      // O fracionamento da relação muda o custo da linha: a liberação antiga não serve mais.
      await client.query('SELECT app.update_product_supplier($1, 2)', [it.product_supplier_id]);
      const [row] = await posting(client, id);
      expect(row).toMatchObject({ unit_cost: '15.000000', cost_status: 'locked' });
      await expectCode(client, () => post(client, id), 'FA935');
      await release(client, it.id);
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_invoice_item_cost_release WHERE item_id = $1', [it.id])).rows[0].n).toBe(2);
      await post(client, id);
    });
  });

  it('o Gerente lança, mas não libera custo', async () => {
    const prod = { id: null, code: null };
    await asUser(a.admin.id, async (client) => {
      Object.assign(prod, await product(client));
      await toleranceRule(client, prod, 5);
      await post(client, await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' }));
      const locked = await invoiceFor(client, prod, { quantity: '1', productsValue: '20.00' });
      const fine = await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' });
      const [it] = await itemsOf(client, locked);
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [manager.id]);
      await expectCode(client, () => release(client, it.id), 'FA002');
      await post(client, fine);
      expect(await statusOf(client, fine)).toBe('posted');
    });
  });
});

describe('lotes', () => {
  async function tracked(client, data = {}) {
    const prod = await product(client, data);
    await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
    return prod;
  }

  it('lotes do XML entram um a um, com o fracionamento e o MS da nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client, { fractionQuantity: 3 });
      const id = await invoiceFor(client, prod, {
        quantity: '3', productsValue: '30.00', anvisaCode: '1234567890123',
        batches: [
          { number: 'b2', quantity: '1', expiresOn: '2029-06-01' },
          { number: 'a1', quantity: '2', expiresOn: '2028-01-01' },
        ],
      });
      expect((await posting(client, id))[0]).toMatchObject({ batch_required: true, batch_status: 'ok' });
      await post(client, id);
      const { rows } = await client.query(
        `SELECT pb.batch_number, pb.expires_on::text, pb.ms_registration, m.quantity
           FROM v_stock_movement m JOIN v_product_batch pb ON pb.id = m.batch_id
          WHERE m.product_id = $1 ORDER BY pb.expires_on`, [prod.id],
      );
      expect(rows).toEqual([
        { batch_number: 'A1', expires_on: '2028-01-01', ms_registration: '1234567890123', quantity: '6.000' },
        { batch_number: 'B2', expires_on: '2029-06-01', ms_registration: '1234567890123', quantity: '3.000' },
      ]);
      expect(await averageCost(client, prod.id)).toBe('3.333333');
    });
  });

  it('o último lote fica com a sobra do arredondamento', async () => {
    await asUser(a.admin.id, async (client) => {
      // 0,333 × 1,5 arredonda para 0,500 em cada lote: o último fica com 0,500, e não 0,501.
      const prod = await tracked(client, { fractionQuantity: 1.5 });
      const id = await invoiceFor(client, prod, {
        quantity: '1', productsValue: '10.00',
        batches: [
          { number: 'X1', quantity: '0.333', expiresOn: '2028-01-01' },
          { number: 'X2', quantity: '0.333', expiresOn: '2029-01-01' },
          { number: 'X3', quantity: '0.334', expiresOn: '2030-01-01' },
        ],
      });
      await post(client, id);
      expect(await stockOf(client, prod.id)).toBe('1.500');
      const { rows } = await client.query(
        'SELECT m.quantity FROM v_stock_movement m JOIN v_product_batch pb ON pb.id = m.batch_id WHERE m.product_id = $1 ORDER BY pb.batch_number', [prod.id],
      );
      expect(rows.map((r) => r.quantity)).toEqual(['0.500', '0.500', '0.500']);
    });
  });

  it('lote que já existe fica com o MS que tem e precisa ter a mesma validade', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client);
      await post(client, await invoiceFor(client, prod, { anvisaCode: '1111111111111', batches: [{ number: 'L1', quantity: '2', expiresOn: '2028-01-01' }] }));
      await post(client, await invoiceFor(client, prod, { anvisaCode: '2222222222222', batches: [{ number: 'L1', quantity: '2', expiresOn: '2028-01-01' }] }));
      const { rows } = await client.query('SELECT ms_registration FROM v_product_batch WHERE product_id = $1', [prod.id]);
      expect(rows).toEqual([{ ms_registration: '1111111111111' }]);
      expect(await stockOf(client, prod.id)).toBe('4.000');
      const id = await invoiceFor(client, prod, { batches: [{ number: 'L1', quantity: '2', expiresOn: '2030-01-01' }] });
      await expectCode(client, () => post(client, id), 'FA804');
    });
  });

  it('sem lote, com soma diferente ou vencido, não lança', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client);
      const missing = await invoiceFor(client, prod);
      expect((await posting(client, missing))[0].batch_status).toBe('missing');
      await expectCode(client, () => post(client, missing), 'FA936');

      const mismatch = await invoiceFor(client, prod, { batches: [{ number: 'L1', quantity: '1', expiresOn: '2028-01-01' }] });
      expect((await posting(client, mismatch))[0].batch_status).toBe('mismatch');
      await expectCode(client, () => post(client, mismatch), 'FA936');

      const expired = await invoiceFor(client, prod, { batches: [{ number: 'L1', quantity: '2', expiresOn: '2020-01-01' }] });
      expect((await posting(client, expired))[0].batch_status).toBe('expired');
      await expectCode(client, () => post(client, expired), 'FA937');
    });
  });

  it('lotes digitados trocam os do XML, que ficam guardados', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client);
      const id = await invoiceFor(client, prod, { batches: [{ number: 'ERRADO', quantity: '2', expiresOn: '2020-01-01' }] });
      const [it] = await itemsOf(client, id);
      await setBatches(client, it.id, [
        { number: ' n1 ', quantity: '1.5', expiresOn: '2028-01-01', manufacturedOn: '2026-01-01' },
        { number: 'N2', quantity: '0.5', expiresOn: '2029-01-01' },
      ]);
      const { rows } = await client.query(
        'SELECT batch_number, source, deleted_at IS NOT NULL AS gone FROM purchase_invoice_item_batch WHERE item_id = $1 ORDER BY batch_number', [it.id],
      );
      expect(rows).toEqual([
        { batch_number: 'ERRADO', source: 'xml', gone: true },
        { batch_number: 'N1', source: 'manual', gone: false },
        { batch_number: 'N2', source: 'manual', gone: false },
      ]);
      await post(client, id);
      expect(await stockOf(client, prod.id)).toBe('2.000');
    });
  });

  it.each([
    ['sem número', [{ number: ' ', quantity: '1', expiresOn: '2028-01-01' }]],
    ['número longo', [{ number: 'X'.repeat(21), quantity: '1', expiresOn: '2028-01-01' }]],
    ['repetido', [{ number: 'a', quantity: '1', expiresOn: '2028-01-01' }, { number: 'A', quantity: '1', expiresOn: '2028-01-01' }]],
    ['quantidade zero', [{ number: 'A', quantity: '0', expiresOn: '2028-01-01' }]],
    ['quantidade inválida', [{ number: 'A', quantity: 'muito', expiresOn: '2028-01-01' }]],
    ['sem validade', [{ number: 'A', quantity: '1' }]],
    ['data inválida', [{ number: 'A', quantity: '1', expiresOn: '2028-02-31' }]],
    ['fabricação depois da validade', [{ number: 'A', quantity: '1', expiresOn: '2028-01-01', manufacturedOn: '2028-02-01' }]],
    ['não é lista', { number: 'A' }],
  ])('lote digitado inválido: %s', async (_label, batches) => {
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client);
      const [it] = await itemsOf(client, await invoiceFor(client, prod));
      await expectCode(client, () => setBatches(client, it.id, batches), 'FA936');
    });
  });

  it('mais de 50 lotes é recusado', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client);
      const [it] = await itemsOf(client, await invoiceFor(client, prod));
      const many = Array.from({ length: 51 }, (_, i) => ({ number: `L${i}`, quantity: '1', expiresOn: '2028-01-01' }));
      await expectCode(client, () => setBatches(client, it.id, many), 'FA936');
      await setBatches(client, it.id, many.slice(0, 50));
    });
  });

  it('produto que não controla lote ignora os lotes da nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { batches: [{ number: 'L1', quantity: '2', expiresOn: '2020-01-01' }] });
      expect((await posting(client, id))[0].batch_status).toBe('not_required');
      await post(client, id);
      const { rows } = await client.query('SELECT batch_id FROM v_stock_movement WHERE product_id = $1', [prod.id]);
      expect(rows).toEqual([{ batch_id: null }]);
    });
  });
});

describe('PMC', () => {
  it('grava o PMC da nota para o estado e a região da filial, sem repetir o vigente', async () => {
    await asUser(a.admin.id, async (client) => {
      await client.query('SELECT app.set_branch_location($1, $2, $3)', [a.branch1.id, 'AM', 'manaus_free_zone']);
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { pmc: '25.90' }));
      await post(client, await invoiceFor(client, prod, { pmc: '25.90' }));
      await post(client, await invoiceFor(client, prod, { pmc: '0' }));
      const { rows } = await client.query('SELECT state, pmc_region, value, source FROM v_product_pmc WHERE product_id = $1', [prod.id]);
      expect(rows).toEqual([{ state: 'AM', pmc_region: 'manaus_free_zone', value: '25.90', source: 'invoice' }]);
    });
  });

  it('o PMC da nota é gravado por unidade do estoque', async () => {
    await asUser(a.admin.id, async (client) => {
      await client.query('SELECT app.set_branch_location($1, $2, NULL)', [a.branch1.id, 'SP']);
      const prod = await product(client, { fractionQuantity: 10 });
      await post(client, await invoiceFor(client, prod, { pmc: '25.90' }));
      await post(client, await invoiceFor(client, prod, { pmc: '25.90' }));
      const { rows } = await client.query('SELECT value, app.effective_pmc(product_id, $2, NULL) AS current FROM v_product_pmc WHERE product_id = $1', [prod.id, 'SP']);
      expect(rows).toEqual([{ value: '2.59', current: '2.59' }]);
    });
  });

  it('filial sem estado não grava PMC', async () => {
    await asUser(a.admin.id, async (client) => {
      await client.query('SELECT app.set_branch_location($1, NULL, NULL)', [a.branch1.id]);
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { pmc: '25.90' }));
      expect((await client.query('SELECT 1 FROM v_product_pmc WHERE product_id = $1', [prod.id])).rows).toEqual([]);
    });
  });
});

describe('estorno', () => {
  it('desfaz o estoque e o custo pela conta inversa e volta a nota para a conferência', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await toleranceRule(client, prod, 5);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      const id = await invoiceFor(client, prod, { quantity: '30', productsValue: '600.00' });
      const [it] = await itemsOf(client, id);
      await release(client, it.id);
      await post(client, id);
      expect(await averageCost(client, prod.id)).toBe('17.500000');

      await expectCode(client, () => reverse(client, id, ' '), 'FA302');
      await reverse(client, id);
      expect(await statusOf(client, id)).toBe('review');
      expect(await stockOf(client, prod.id)).toBe('10.000');
      expect(await averageCost(client, prod.id)).toBe('10.000000');
      const { rows: movements } = await client.query(
        'SELECT quantity, reason, reversal_of IS NOT NULL AS reversal FROM v_stock_movement WHERE purchase_invoice_item_id = $1 ORDER BY id', [it.id],
      );
      expect(movements).toEqual([
        { quantity: '30.000', reason: expect.stringMatching(/^NOTA /), reversal: false },
        { quantity: '-30.000', reason: 'PRODUTO LIGADO ERRADO', reversal: true },
      ]);
      const { rows: events } = await client.query('SELECT kind, reason FROM v_purchase_invoice_event WHERE invoice_id = $1 ORDER BY id', [id]);
      expect(events).toEqual([{ kind: 'posted', reason: null }, { kind: 'reversed', reason: 'Produto ligado errado' }]);
      // A liberação cai junto: o lançamento de novo pede outra.
      expect((await posting(client, id))[0].cost_status).toBe('locked');
      await expectCode(client, () => reverse(client, id), 'FA939');

      await release(client, it.id);
      await post(client, id);
      expect(await stockOf(client, prod.id)).toBe('40.000');
      expect(await averageCost(client, prod.id)).toBe('17.500000');
      await reverse(client, id);
      expect(await averageCost(client, prod.id)).toBe('10.000000');
    });
  });

  it('com venda no meio, a conta inversa usa o saldo de agora', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      const id = await invoiceFor(client, prod, { quantity: '10', productsValue: '300.00' });
      await post(client, id);
      await loss(client, prod, 5);
      // Saldo 15 a 20,00; tirar 10 a 30,00 deixa 5 a 0,00.
      await reverse(client, id);
      expect(await stockOf(client, prod.id)).toBe('5.000');
      expect(await averageCost(client, prod.id)).toBe('0.000000');
    });
  });

  it('conta inversa negativa volta o custo de antes da entrada', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      const id = await invoiceFor(client, prod, { quantity: '10', productsValue: '500.00' });
      await post(client, id);
      await loss(client, prod, 5);
      await reverse(client, id);
      expect(await averageCost(client, prod.id)).toBe('10.000000');
    });
  });

  it('estorno da primeira entrada deixa o produto sem custo', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod);
      await post(client, id);
      await reverse(client, id);
      expect(await averageCost(client, prod.id)).toBeNull();
      expect((await posting(client, id))[0].cost_status).toBe('first_entry');
    });
  });

  it('se parte do que entrou já saiu, só quem pode deixar negativo estorna', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' });
      await post(client, id);
      await loss(client, prod, 1);
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [manager.id]);
      await expectCode(client, () => reverse(client, id), 'FA763');
      expect(await statusOf(client, id)).toBe('posted');
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [a.admin.id]);
      await reverse(client, id);
      expect(await stockOf(client, prod.id)).toBe('-1.000');
      const { rows } = await client.query(
        'SELECT negative_allowed_by FROM v_stock_movement WHERE product_id = $1 AND reversal_of IS NOT NULL', [prod.id],
      );
      expect(rows).toEqual([{ negative_allowed_by: a.admin.id }]);
    });
  });

  it('estorna também os lotes', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
      const id = await invoiceFor(client, prod, { batches: [{ number: 'L1', quantity: '1', expiresOn: '2028-01-01' }, { number: 'L2', quantity: '1', expiresOn: '2029-01-01' }] });
      await post(client, id);
      await reverse(client, id);
      const { rows } = await client.query(
        `SELECT pb.batch_number, sb.quantity FROM v_stock_balance sb JOIN v_product_batch pb ON pb.id = sb.batch_id
          WHERE sb.product_id = $1 ORDER BY pb.batch_number`, [prod.id],
      );
      expect(rows).toEqual([{ batch_number: 'L1', quantity: '0.000' }, { batch_number: 'L2', quantity: '0.000' }]);
    });
  });
});

describe('permissões', () => {
  it('quem só confere não lança nem estorna; o Gerente lança e estorna', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod);
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [buyer.id]);
      await expectCode(client, () => post(client, id), 'FA002');
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [manager.id]);
      await post(client, id);
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [buyer.id]);
      await expectCode(client, () => reverse(client, id), 'FA002');
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [manager.id]);
      await reverse(client, id);
    });
  });

  it('o Gerente não lança em filial que não é dele', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, {}, { destCnpj: a.branch2.cnpj });
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [manager.id]);
      await expectCode(client, () => post(client, id), 'FA002');
      await expectCode(client, () => client.query('SELECT * FROM app.purchase_invoice_posting($1)', [id]), 'FA006');
    });
  });

  it('outro grupo não enxerga nem lança', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod);
      const [it] = await itemsOf(client, id);
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [b.admin.id]);
      await expectCode(client, () => post(client, id), 'FA006');
      await expectCode(client, () => reverse(client, id), 'FA006');
      await expectCode(client, () => release(client, it.id), 'FA006');
      await expectCode(client, () => setBatches(client, it.id, []), 'FA006');
      await expectCode(client, () => client.query('SELECT * FROM app.purchase_invoice_posting($1)', [id]), 'FA006');
    });
  });

  it('custo médio só aparece para quem vê compras na filial', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod));
      await post(client, await invoiceFor(client, prod, {}, { destCnpj: a.branch2.cnpj }));
      const costs = await client.query('SELECT branch_id, average_cost, stock_quantity FROM app.product_average_costs($1)', [prod.id]);
      expect(costs.rows).toHaveLength(2);
      expect(costs.rows[0]).toMatchObject({ average_cost: '10.500000', stock_quantity: '2.000' });

      await client.query(`SELECT set_config('app.user_id', $1, true)`, [manager.id]);
      expect((await client.query('SELECT branch_id FROM app.product_average_costs($1)', [prod.id])).rows).toEqual([{ branch_id: a.branch1.id }]);
      expect((await client.query('SELECT DISTINCT branch_id FROM v_product_cost WHERE product_id = $1', [prod.id])).rows).toEqual([{ branch_id: a.branch1.id }]);
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [a.oneBranchUser.id]);
      expect((await client.query('SELECT 1 FROM app.product_average_costs($1)', [prod.id])).rows).toEqual([]);
      expect((await client.query('SELECT 1 FROM v_product_cost WHERE product_id = $1', [prod.id])).rows).toEqual([]);
      expect((await client.query('SELECT 1 FROM v_purchase_invoice_event')).rows).toEqual([]);
    });
  });

  it('a API não escreve direto nas tabelas novas', async () => {
    const client = await appPool.connect();
    try {
      for (const table of ['product_cost', 'purchase_invoice_item_cost_release', 'purchase_invoice_event']) {
        await expect(client.query(`DELETE FROM ${table}`)).rejects.toThrow(/permission denied/);
      }
      await expect(client.query('SELECT app.purchase_item_check(gen_random_uuid())')).rejects.toThrow(/permission denied/);
    } finally {
      client.release();
    }
  });
});

describe('integridade', () => {
  it('custo, liberação e histórico não mudam depois de gravados', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [a.admin.id]);
      const { rows: [{ id: productId }] } = await client.query(
        'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'Produto integridade', barcode: gtin() })],
      );
      const { rows: [{ code }] } = await client.query('SELECT code FROM product_barcode WHERE product_id = $1', [productId]);
      const id = await importInvoice(client, invoice({ items: [item({ barcode: code })] }));
      await post(client, id);
      for (const sql of [
        'UPDATE product_cost SET average_cost = 1 WHERE product_id = $1',
        'UPDATE product_cost SET deleted_at = now() WHERE product_id = $1',
        'UPDATE purchase_invoice_event SET reason = $1::text WHERE kind = \'posted\'',
        'UPDATE stock_movement SET quantity = 1 WHERE product_id = $1',
      ]) {
        await client.query('SAVEPOINT s');
        await expect(client.query(sql, [productId])).rejects.toSatisfy(hasCode('FA104'));
        await client.query('ROLLBACK TO s');
      }
      await client.query('SAVEPOINT s');
      await expect(client.query(
        `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, purchase_invoice_item_id)
         SELECT economic_group_id, branch_id, product_id, 'adjustment', 1, id FROM purchase_invoice_item WHERE invoice_id = $1`, [id],
      )).rejects.toSatisfy(hasCode('FA931'));
      await client.query('ROLLBACK TO s');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('saldo negativo e travas da tabela', () => {
  /** Como dono, com o usuário da API: permite gravar a venda offline que deixa o saldo negativo. */
  async function asOwnerUser(fn) {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query(`SELECT set_config('app.user_id', $1, true)`, [a.admin.id]);
      await fn(client);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  }
  const ownerExpect = async (client, sql, params, code) => {
    await client.query('SAVEPOINT s');
    await expect(client.query(sql, params)).rejects.toSatisfy(hasCode(code));
    await client.query('ROLLBACK TO s');
  };

  it('com saldo negativo pela venda offline, vale o custo da entrada', async () => {
    await asOwnerUser(async (client) => {
      const prod = await product(client);
      await post(client, await invoiceFor(client, prod, { quantity: '10', productsValue: '100.00' }));
      await client.query(
        `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason)
         VALUES ($1, $2, $3, 'sale', -12, 'Venda offline')`, [a.group.id, a.branch1.id, prod.id],
      );
      await post(client, await invoiceFor(client, prod, { quantity: '5', productsValue: '150.00' }));
      expect(await averageCost(client, prod.id)).toBe('30.000000');
    });
  });

  it('situação, origem do lote, estorno e liberação têm trava na tabela', async () => {
    await asOwnerUser(async (client) => {
      const prod = await product(client);
      await toleranceRule(client, prod, 5);
      await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
      const id = await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00', batches: [{ number: 'L1', quantity: '1', expiresOn: '2028-01-01' }] });
      await post(client, id);
      await ownerExpect(client, "UPDATE purchase_invoice SET status = 'reversed' WHERE id = $1", [id], 'FA931');
      const [it] = await itemsOf(client, id);
      await ownerExpect(client, "UPDATE purchase_invoice_item_batch SET source = 'manual' WHERE item_id = $1", [it.id], 'FA104');

      await reverse(client, id);
      const { rows: [cost] } = await client.query('SELECT id FROM product_cost WHERE purchase_invoice_item_id = $1 AND reversal_of IS NOT NULL', [it.id]);
      await ownerExpect(
        client,
        `INSERT INTO product_cost (economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost, purchase_invoice_item_id, reversal_of)
         SELECT economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost, purchase_invoice_item_id, reversal_of
           FROM product_cost WHERE id = $1`,
        [cost.id], 'FA939',
      );

      await post(client, id);
      const locked = await invoiceFor(client, prod, { quantity: '1', productsValue: '30.00', batches: [{ number: 'L1', quantity: '1', expiresOn: '2028-01-01' }] });
      const [lockedItem] = await itemsOf(client, locked);
      await release(client, lockedItem.id);
      await ownerExpect(
        client,
        `INSERT INTO purchase_invoice_item_cost_release (economic_group_id, branch_id, item_id, product_id, entry_cost, average_cost, tolerance, reason, released_by)
         SELECT economic_group_id, branch_id, item_id, product_id, entry_cost, average_cost, tolerance, 'de novo', released_by
           FROM purchase_invoice_item_cost_release WHERE item_id = $1`,
        [lockedItem.id], 'FA941',
      );
    });
  });
});

describe('conferência cega (check-in)', () => {
  const checkin = (client, id) => client.query('SELECT app.purchase_checkin($1) AS c', [id]).then((r) => r.rows[0].c);
  const submit = (client, id, counts) => client.query('SELECT app.submit_purchase_checkin($1, $2::jsonb) AS r', [id, JSON.stringify(counts)]).then((r) => r.rows[0].r);
  const accept = (client, id, reason = 'Faltou na entrega; fornecedor avisado') => client.query('SELECT app.accept_purchase_checkin($1, $2)', [id, reason]);
  const directPost = (client, id) => client.query('SELECT app.confirm_purchase_payable($1, NULL)', [id]);
  const countsOf = (items, quantities) => items.map((it, i) => ({ item_id: it.id, stock_quantity: quantities[i] }));
  /** Nota de dois itens: A (2 caixas, R$ 21) e B (3 caixas, R$ 30). */
  async function twoItems(client) {
    const prodA = await product(client);
    const prodB = await product(client);
    const id = await importInvoice(client, invoice({
      items: [
        item({ barcode: prodA.code, quantity: '2.0000', productsValue: '21.00' }),
        item({ number: 2, barcode: prodB.code, quantity: '3.0000', productsValue: '30.00' }),
      ],
      totals: { products: '51.00', invoice: '51.00' },
    }));
    return { id, prodA, prodB, items: await itemsOf(client, id) };
  }

  it('é cega: a tela recebe os itens sem a quantidade; nota não pronta não abre; lançar sem conferência não pode', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, items } = await twoItems(client);
      const before = await checkin(client, id);
      expect(before).toMatchObject({ status: null, blocker: null, can_count: true, can_accept: true, shortages: [] });
      expect(before.items).toHaveLength(2);
      for (const row of before.items) {
        expect(row).not.toHaveProperty('invoice_quantity');
        expect(row).not.toHaveProperty('counted_quantity');
        expect(row).not.toHaveProperty('divergent');
      }
      await expectCode(client, () => directPost(client, id), 'FA631');
      // Item sem produto: não abre.
      const loose = await importInvoice(client, invoice());
      expect((await checkin(client, loose)).blocker).toBe('unlinked');
      const [looseItem] = await itemsOf(client, loose);
      await expectCode(client, () => submit(client, loose, [{ item_id: looseItem.id, stock_quantity: 2 }]), 'FA628');
      // Contagem incompleta, repetida, negativa, com casas demais ou de item de outra nota.
      const bad = [
        countsOf(items.slice(0, 1), [2]),
        [{ item_id: items[0].id, stock_quantity: 2 }, { item_id: items[0].id, stock_quantity: 3 }],
        countsOf(items, [2, -1]),
        countsOf(items, [2, 3.0001]),
        countsOf(items, [2, '3']),
        [{ item_id: items[0].id, stock_quantity: 2 }, { item_id: looseItem.id, stock_quantity: 3 }],
      ];
      for (const counts of bad) await expectCode(client, () => submit(client, id, counts), 'FA629');
      await expectCode(client, () => client.query("SELECT app.submit_purchase_checkin($1, '{}'::jsonb)", [id]), 'FA629');

      // Em produção, sem a confirmação da Sefaz, não abre.
      const prodC = await product(client);
      const unconfirmed = (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, false) AS id', [
        JSON.stringify(invoice({ environment: 1, items: [item({ barcode: prodC.code })] })), XML, createHash('sha256').update(XML).digest('hex'),
      ])).rows[0].id;
      expect((await checkin(client, unconfirmed)).blocker).toBe('unconfirmed');
      const [unconfirmedItem] = await itemsOf(client, unconfirmed);
      await expectCode(client, () => submit(client, unconfirmed, [{ item_id: unconfirmedItem.id, stock_quantity: 2 }]), 'FA628');

      // Cancelada pelo emitente (a distribuição da Sefaz avisa): não abre.
      const { rows: [{ access_key: key }] } = await client.query('SELECT access_key FROM purchase_invoice WHERE id = $1', [id]);
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
      await client.query('SELECT app.dfe_record_cancellation($1, $2)', [a.branch1.id, key]);
      await client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [a.admin.id]);
      expect((await checkin(client, id)).blocker).not.toBeNull();
    });
  });

  it('bateu: check-in feito, a nota lança e a conferência não muda mais', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, prodA, items } = await twoItems(client);
      expect(await submit(client, id, countsOf(items, [2, 3]))).toEqual({ status: 'done', attempt: 1, divergent: [] });
      const done = await checkin(client, id);
      expect(done).toMatchObject({ status: 'done', attempts: 1, counted_by: a.admin.name });
      // Terminada, as quantidades aparecem.
      expect(done.items[0]).toMatchObject({ invoice_quantity: 2, counted_quantity: 2, divergent: false });
      await expectCode(client, () => submit(client, id, countsOf(items, [2, 3])), 'FA630');
      await expectCode(client, () => accept(client, id), 'FA630');
      await directPost(client, id);
      expect(await statusOf(client, id)).toBe('posted');
      expect(await stockOf(client, prodA.id)).toBe('2.000');
      const audit = (await client.query("SELECT kind, detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'checkin_counted'", [id])).rows;
      expect(audit).toEqual([{ kind: 'checkin_counted', detail: { attempt: 1, status: 'done', divergent_items: 0 } }]);
    });
  });

  it('não bateu: diz só quais itens, conta de novo; aceita com motivo vira entrada com erro, entra o contado e a falta vira devolução pendente', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, prodA, prodB, items } = await twoItems(client);
      const first = await submit(client, id, countsOf(items, [1, 4]));
      expect(first.status).toBe('divergent');
      expect([...first.divergent].sort()).toEqual([items[0].id, items[1].id].sort());
      // A tela sabe quais itens, mas não as quantidades.
      const blind = await checkin(client, id);
      expect(blind).toMatchObject({ status: 'divergent', attempts: 1 });
      expect(blind.items.map((row) => row.divergent)).toEqual([true, true]);
      expect(blind.items[0]).not.toHaveProperty('invoice_quantity');
      expect(blind.items[0]).not.toHaveProperty('counted_quantity');
      await expectCode(client, () => directPost(client, id), 'FA631');
      const panelRow = async () => (await client.query('SELECT app.purchase_entry_panel(NULL) AS p', [])).rows[0].p.rows.find((row) => row.id === id);
      expect(await panelRow()).toMatchObject({ checkin_status: 'divergent', problems: expect.arrayContaining(['checkin_divergent']) });
      // Recontagem: o B bateu, o A não.
      expect(await submit(client, id, countsOf(items, [1, 3]))).toEqual({ status: 'divergent', attempt: 2, divergent: [items[0].id] });
      // Só quem tem a permissão aceita, e com motivo.
      await client.query("SELECT set_config('app.user_id', $1, true)", [manager.id]);
      await expectCode(client, () => accept(client, id), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      await expectCode(client, () => accept(client, id, '  '), 'FA632');
      await expectCode(client, () => accept(client, id, null), 'FA632');
      await accept(client, id);
      const accepted = await checkin(client, id);
      expect(accepted).toMatchObject({ status: 'accepted', accepted_by: a.admin.name, accept_reason: 'FALTOU NA ENTREGA; FORNECEDOR AVISADO' });
      expect(accepted.items[0]).toMatchObject({ invoice_quantity: 2, counted_quantity: 1, divergent: true });
      expect(await panelRow()).toMatchObject({ checkin_status: 'accepted', problems: expect.arrayContaining(['entry_error']) });
      expect((await panelRow()).problems).not.toContain('checkin_divergent');
      expect(accepted.shortages).toEqual([{ item_number: 1, description: 'ITEM DE TESTE', quantity: 1, value: 10.5, status: 'pending' }]);
      // Entra o contado; o custo por unidade continua o da nota (R$ 21 ÷ 2), não R$ 21 ÷ 1.
      await directPost(client, id);
      expect(await stockOf(client, prodA.id)).toBe('1.000');
      expect(await stockOf(client, prodB.id)).toBe('3.000');
      expect(Number(await averageCost(client, prodA.id))).toBe(10.5);
      const kinds = (await client.query("SELECT kind, detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind LIKE 'checkin%' ORDER BY occurred_at, id", [id])).rows;
      expect(kinds.map((row) => row.kind)).toEqual(['checkin_counted', 'checkin_counted', 'checkin_accepted']);
      expect(kinds[2].detail).toEqual({ reason: 'Faltou na entrega; fornecedor avisado', shortages: 1 });
    });
  });

  it('sobra entra pelo contado; item que não chegou (zero) fica de fora do estoque e do custo', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, prodA, prodB, items } = await twoItems(client);
      await submit(client, id, countsOf(items, [0, 5]));
      await accept(client, id, 'Item 1 não veio; veio a mais do 2');
      await directPost(client, id);
      expect(await stockOf(client, prodA.id)).toBe('0');
      expect(await averageCost(client, prodA.id)).toBeNull();
      expect(await stockOf(client, prodB.id)).toBe('5.000');
      expect(Number(await averageCost(client, prodB.id))).toBe(10);
      // Só a falta vira devolução; a sobra não.
      expect((await checkin(client, id)).shortages).toEqual([{ item_number: 1, description: 'ITEM DE TESTE', quantity: 2, value: 21, status: 'pending' }]);
    });
  });

  it('com lote: os lotes conferem com o contado, não com a nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
      const id = await invoiceFor(client, prod, {
        quantity: '3', productsValue: '30.00', batches: [{ number: 'L1', quantity: '3', expiresOn: '2029-06-01' }],
      });
      const [it] = await itemsOf(client, id);
      await submit(client, id, [{ item_id: it.id, stock_quantity: 2 }]);
      await accept(client, id);
      // Os lotes do XML somam 3, e entraram 2: precisa acertar os lotes.
      expect((await posting(client, id))[0]).toMatchObject({ batch_status: 'mismatch' });
      await expectCode(client, () => directPost(client, id), 'FA936');
      await setBatches(client, it.id, [{ number: 'L1', quantity: '2', expiresOn: '2029-06-01' }]);
      expect((await posting(client, id))[0]).toMatchObject({ batch_status: 'ok' });
      await directPost(client, id);
      expect(await stockOf(client, prod.id)).toBe('2.000');
    });
  });

  it('só quem tem a permissão confere; as permissões novas não vêm em perfil nenhum além do Administrador; outro grupo não vê', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, items } = await twoItems(client);
      await client.query("SELECT set_config('app.user_id', $1, true)", [buyer.id]);
      expect(await checkin(client, id)).toMatchObject({ can_count: false, can_accept: false });
      await expectCode(client, () => submit(client, id, countsOf(items, [2, 3])), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => checkin(client, id), 'FA006');
    });
    const { rows } = await ownerPool.query(
      `SELECT r.name FROM role_permission rp JOIN role r ON r.id = rp.role_id JOIN permission p ON p.id = rp.permission_id
        WHERE p.code IN ('purchases.checkin', 'purchases.checkin_accept') AND rp.deleted_at IS NULL`,
    );
    expect(rows).toEqual([]);
  });
});

describe('contas a pagar da nota', () => {
  const payable = (client, id) => client.query('SELECT app.purchase_payable($1) AS p', [id]).then((r) => r.rows[0].p);
  const preview = (client, id, total) => client.query('SELECT app.purchase_payable_preview($1, $2) AS p', [id, total]).then((r) => r.rows[0].p);
  const confirm = (client, id, titles = null) =>
    client.query('SELECT app.confirm_purchase_payable($1, $2::jsonb) AS r', [id, titles === null ? null : JSON.stringify(titles)]).then((r) => r.rows[0].r);
  const checkinAll = (client, id) => submitFullCount(client, id);
  /** Nota com os itens informados ([quantidade, valor]), já ligados a produtos. */
  async function noteWith(client, lines) {
    const products = [];
    for (let i = 0; i < lines.length; i += 1) products.push(await product(client));
    const total = lines.reduce((sum, [, value]) => sum + value, 0).toFixed(2);
    const id = await importInvoice(client, invoice({
      items: lines.map(([quantity, value], i) => item({ number: i + 1, barcode: products[i].code, quantity: String(quantity), productsValue: value.toFixed(2) })),
      totals: { products: total, invoice: total },
    }));
    return { id, products };
  }

  it('sem duplicatas sugere um título com o valor da nota; com elas, os títulos do XML; só confirma depois do check-in', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await noteWith(client, [[2, 21]]);
      const before = await payable(client, id);
      expect(before).toMatchObject({
        source: 'suggested', invoice_total: 21, content_pending: true, can_confirm: false, confirmed: null,
        suggestion: [{ number: null, due_date: '2026-11-20', amount: 21 }],
      });
      expect(before.items).toEqual([{ item_number: 1, description: 'ITEM DE TESTE', value: 21 }]);
      await expectCode(client, () => confirm(client, id), 'FA631');
      await checkinAll(client, id);
      expect((await payable(client, id)).can_confirm).toBe(true);
      // As duplicatas do XML chegam (a leitura do conteúdo).
      await client.query('SELECT app.store_purchase_content($1, $2::jsonb, $3::jsonb)', [id, '{}', JSON.stringify([
        { number: '001', dueDate: '2026-12-20', amount: '10.00' }, { number: '002', dueDate: null, amount: '11.00' },
      ])]);
      expect(await payable(client, id)).toMatchObject({
        source: 'xml', content_pending: false,
        suggestion: [{ number: '001', due_date: '2026-12-20', amount: 10 }, { number: '002', due_date: '2026-11-20', amount: 11 }],
      });
      expect(await confirm(client, id)).toEqual({ payable_total: 21, difference: 0, status: 'posted' });
      expect(await statusOf(client, id)).toBe('posted');
      const done = await payable(client, id);
      expect(done.confirmed).toMatchObject({
        edited: false, payable_total: 21, invoice_total: 21, difference: 0, confirmed_by: a.admin.name,
        titles: [{ line: 1, number: '001', due_date: '2026-12-20', amount: 10, status: 'open' }, { line: 2, number: '002', due_date: '2026-11-20', amount: 11, status: 'open' }],
      });
      expect(done.can_confirm).toBe(false);
      const audit = (await client.query("SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'payable_confirmed'", [id])).rows;
      expect(audit).toEqual([{ detail: { source: 'xml', edited: false, titles: 2, payable_total: 21, invoice_total: 21, difference: 0 } }]);
      await expectCode(client, () => confirm(client, id), 'FA938');
    });
  });

  it('total diferente da nota: avisa a diferença e o percentual, rateia pelo valor de cada item e soma ao custo', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, products } = await noteWith(client, [[2, 21], [3, 30]]);
      await checkinAll(client, id);
      // R$ 56,10 contra R$ 51,00: R$ 5,10 a mais (10%); A tem 41,18% do valor, B 58,82%.
      const p = await preview(client, id, 56.1);
      expect(p).toMatchObject({ invoice_total: 51, payable_total: 56.1, difference: 5.1, percent: 10 });
      expect(p.apportionment.map((row) => [row.item_number, row.value, row.share, row.adjustment])).toEqual([[1, 21, 41.1765, 2.1], [2, 30, 58.8235, 3]]);
      const result = await confirm(client, id, [
        { number: 'A1', due_date: '2026-12-10', amount: 30 }, { due_date: '2027-01-10', amount: 26.1 },
      ]);
      expect(result).toEqual({ payable_total: 56.1, difference: 5.1, status: 'posted' });
      // O ajuste entra no custo de entrada: A (21 + 2,10) ÷ 2 e B (30 + 3) ÷ 3.
      expect(Number(await averageCost(client, products[0].id))).toBe(11.55);
      expect(Number(await averageCost(client, products[1].id))).toBe(11);
      expect((await payable(client, id)).confirmed).toMatchObject({
        edited: true, difference: 5.1,
        apportionment: [{ item_number: 1, value: 21, adjustment: 2.1 }, { item_number: 2, value: 30, adjustment: 3 }],
      });
    });
  });

  it('a menos também rateia; o último item fica com a sobra do arredondamento', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, products } = await noteWith(client, [[1, 10], [1, 10], [1, 10]]);
      await checkinAll(client, id);
      expect((await preview(client, id, 29)).apportionment.map((row) => row.adjustment)).toEqual([-0.33, -0.33, -0.34]);
      await confirm(client, id, [{ due_date: '2026-12-01', amount: 29 }]);
      expect(Number(await averageCost(client, products[2].id))).toBe(9.66);
      expect(Number(await averageCost(client, products[0].id))).toBe(9.67);
    });
  });

  it('títulos inválidos não passam; estornada, confirma de novo e os títulos antigos saem', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await noteWith(client, [[2, 21]]);
      await checkinAll(client, id);
      const bad = [
        [], [{ due_date: '2026-12-01', amount: 0 }], [{ due_date: '2026-12-01', amount: 1.001 }], [{ amount: 21 }],
        [{ due_date: '2026-02-30', amount: 21 }], [{ due_date: '2026-12-01', amount: '21' }], [{ due_date: '2026-12-01', amount: 21, number: '   ' }],
        Array.from({ length: 121 }, () => ({ due_date: '2026-12-01', amount: 1 })), { due_date: '2026-12-01', amount: 21 },
      ];
      for (const titles of bad) await expectCode(client, () => confirm(client, id, titles), 'FA633');
      await expectCode(client, () => preview(client, id, 0), 'FA633');
      await expectCode(client, () => preview(client, id, 1.234), 'FA633');
      // Quem confere mas não lança não confirma.
      await client.query("SELECT set_config('app.user_id', $1, true)", [buyer.id]);
      expect((await payable(client, id)).can_confirm).toBe(false);
      await expectCode(client, () => confirm(client, id), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      await confirm(client, id, [{ due_date: '2026-12-01', amount: 21 }]);
      await reverse(client, id);
      expect(await statusOf(client, id)).toBe('review');
      await confirm(client, id, [{ due_date: '2026-12-15', amount: 10 }, { due_date: '2027-01-15', amount: 11 }]);
      const titles = (await client.query('SELECT due_date::text, amount::float FROM v_purchase_payable WHERE invoice_id = $1 ORDER BY line', [id])).rows;
      expect(titles).toEqual([{ due_date: '2026-12-15', amount: 10 }, { due_date: '2027-01-15', amount: 11 }]);
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_payable WHERE invoice_id = $1', [id])).rows[0].n).toBe(3);
      expect((await client.query('SELECT count(*)::int AS n FROM v_purchase_payable_confirmation WHERE invoice_id = $1', [id])).rows[0].n).toBe(1);
    });
  });

  it('lançar sem o contas a pagar não pode, por nenhum caminho; outro grupo não vê', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await noteWith(client, [[2, 21]]);
      await checkinAll(client, id);
      await expectCode(client, () => client.query('SELECT app.post_purchase_invoice($1)', [id]), 'FA634');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => payable(client, id), 'FA006');
      await expectCode(client, () => preview(client, id, 10), 'FA006');
    });
  });
});

describe('atualização de preços depois da entrada', () => {
  const screen = (client, id) => client.query('SELECT app.purchase_price_update($1) AS p', [id]).then((r) => r.rows[0].p);
  const apply = (client, id, items) => client.query('SELECT app.apply_purchase_prices($1, $2::jsonb) AS r', [id, JSON.stringify(items)]).then((r) => r.rows[0].r.applied);
  const setPrice = (client, productId, price, branch = null) => client.query('SELECT app.set_product_price($1, $2, $3, $4)', [productId, branch, price, 'Tabela']);
  const priceAt = (client, productId) => client.query('SELECT app.effective_price_at($1, $2, now()) AS p', [productId, a.branch1.id]).then((r) => Number(r.rows[0].p));
  const pricing = (client, productId) => client.query('SELECT * FROM app.effective_pricing($1, $2)', [productId, a.branch1.id]).then((r) => r.rows[0]);
  /** Nota de um produto lançada (com o check-in e o contas a pagar sugerido). */
  const enter = async (client, prod, quantity, value, extra = {}) => {
    const id = await invoiceFor(client, prod, { quantity: String(quantity), productsValue: value.toFixed(2), ...extra }, {
      totals: { products: value.toFixed(2), invoice: value.toFixed(2) },
    });
    await post(client, id);
    return id;
  };

  it('sugere pelo custo novo e a margem; sem margem no cadastro, a que o preço de hoje dá; custo igual fica de fora; PMC aparece', async () => {
    await asUser(a.admin.id, async (client) => {
      // A filial com estado: o PMC da nota passa a valer nela.
      await client.query('SELECT app.set_branch_location($1, $2, $3)', [a.branch1.id, 'SP', null]);
      const family = (await client.query("SELECT app.create_product_group('price_family', $1) AS id", [`Família ${randomInt(1e9)}`])).rows[0].id;
      const prodA = await product(client, { priceFamilyId: family });
      const sibling = await product(client, { priceFamilyId: family });
      // Outro da família, com PMC na filial: não muda junto.
      const siblingPmc = await product(client, { priceFamilyId: family });
      await client.query('SELECT app.add_product_pmc($1, $2, NULL, 50)', [siblingPmc.id, 'SP']);
      await setPrice(client, siblingPmc.id, 18);
      const prodD = await product(client);
      const same = await product(client);
      const withPmc = await product(client);
      // Custos de antes: A R$ 10, igual R$ 5; preços de hoje.
      await enter(client, prodA, 1, 10);
      await enter(client, same, 1, 5);
      await setPrice(client, prodA.id, 20);
      await setPrice(client, sibling.id, 19);
      await setPrice(client, prodD.id, 9);
      await setPrice(client, same.id, 8);
      // D com margem de 40% no cadastro.
      await client.query('SELECT app.set_product_pricing($1, NULL, 40, NULL, $2)', [prodD.id, 'Margem da rede']);
      await expectCode(client, () => client.query('SELECT app.set_product_pricing($1, NULL, NULL, NULL, NULL)', [prodD.id]), 'FA635');
      await expectCode(client, () => client.query('SELECT app.set_product_pricing($1, NULL, 100, NULL, NULL)', [prodD.id]), 'FA635');

      const id = await importInvoice(client, invoice({
        items: [
          item({ barcode: prodA.code, quantity: '1', productsValue: '12.00' }),
          item({ number: 2, barcode: prodD.code, quantity: '1', productsValue: '6.00' }),
          item({ number: 3, barcode: same.code, quantity: '1', productsValue: '5.00' }),
          item({ number: 4, barcode: withPmc.code, quantity: '1', productsValue: '7.00', pmc: '30.00' }),
        ],
        totals: { products: '30.00', invoice: '30.00' },
      }));
      expect(await screen(client, id)).toMatchObject({ posted: false, can_apply: false, items: [] });
      await expectCode(client, () => apply(client, id, []), 'FA636');
      await post(client, id);

      const s = await screen(client, id);
      expect(s).toMatchObject({ posted: true, done: null, can_apply: true });
      // O igual (custo 5 → 5) fica de fora; o de PMC aparece, com o PMC da UF da filial.
      expect(s.items.map((row) => row.item_number)).toEqual([1, 2, 4]);
      expect(s.items[2]).toMatchObject({ product_id: withPmc.id, pmc: 30, factory_price: null, decision: null });
      // A: sem margem no cadastro, 50% (R$ 20 sobre R$ 10); custo 12 → R$ 24,00, sobe.
      expect(s.items[0]).toMatchObject({
        product_id: prodA.id, entry_cost: 12, previous_cost: 10, current_price: 20, margin_percent: 50, margin_source: 'current', suggested_price: 24,
        family: { id: family, key: `${family}:${a.branch1.id}` },
      });
      // Os produtos da família vêm uma vez só, fora das linhas (com o da própria linha junto).
      expect(s.items[0].family).not.toHaveProperty('products');
      expect(Object.keys(s.families)).toEqual([s.items[0].family.key]);
      expect(s.families[s.items[0].family.key]).toHaveLength(3);
      expect(s.families[s.items[0].family.key]).toEqual(expect.arrayContaining([
        expect.objectContaining({ product_id: prodA.id }),
        expect.objectContaining({ product_id: sibling.id, current_price: 19, has_pmc: false }),
        expect.objectContaining({ product_id: siblingPmc.id, current_price: 18, has_pmc: true }),
      ]));
      expect(s.items[0]).toMatchObject({
      });
      // D: primeira entrada, margem do cadastro 40%: 6 ÷ 0,6 = R$ 10,00.
      expect(s.items[1]).toMatchObject({ product_id: prodD.id, entry_cost: 6, previous_cost: null, margin_percent: 40, margin_source: 'product', suggested_price: 10, family: null });

      // Aplica A (com a família) e D com outro preço.
      await expectCode(client, () => apply(client, id, [{ product_id: same.id, price: 9 }]), 'FA637');
      await expectCode(client, () => apply(client, id, [{ product_id: prodA.id, price: 0 }]), 'FA637');
      await expectCode(client, () => apply(client, id, [{ product_id: prodA.id, price: 24.001 }]), 'FA637');
      await expectCode(client, () => apply(client, id, [{ product_id: prodA.id, price: '24' }]), 'FA637');
      expect(await apply(client, id, [{ product_id: prodA.id, price: 24, family: true }, { product_id: prodD.id, price: 9.9 }])).toBe(3);
      expect(await priceAt(client, prodA.id)).toBe(24);
      expect(await priceAt(client, sibling.id)).toBe(24);
      expect(await priceAt(client, siblingPmc.id)).toBe(18);
      expect(await priceAt(client, prodD.id)).toBe(9.9);
      expect(await priceAt(client, same.id)).toBe(8);
      // Custo e margem do cadastro na filial: A 12 e 50%; D 6 e (9,90 − 6) ÷ 9,90 = 39,39%.
      expect(await pricing(client, prodA.id)).toMatchObject({ margin_percent: '50.00', reference_cost: '12.000000' });
      expect(await pricing(client, prodD.id)).toMatchObject({ margin_percent: '39.39', reference_cost: '6.000000' });
      // O preço da nota é o da rede: nenhuma filial ganha preço específico.
      expect((await client.query('SELECT count(*)::int AS n FROM product_price WHERE product_id = ANY ($1) AND branch_id IS NOT NULL', [[prodA.id, sibling.id, prodD.id]])).rows[0].n).toBe(0);
      expect(Number((await client.query('SELECT app.effective_price_at($1, $2, now()) AS p', [prodA.id, a.branch2.id])).rows[0].p)).toBe(24);
      const reasons = (await client.query("SELECT reason FROM product_price WHERE product_id = ANY ($1) AND branch_id IS NULL AND reason LIKE 'ENTRADA%' ORDER BY created_at, id", [[prodA.id, sibling.id]])).rows;
      expect(reasons.map((r) => r.reason)).toEqual([expect.stringMatching(/^ENTRADA NF-E \d+ SÉRIE 1$/), expect.stringMatching(/^ENTRADA NF-E \d+ SÉRIE 1 \(FAMÍLIA DE PREÇO\)$/)]);
      // Só os enviados foram gravados: o de PMC continua pendente; os aplicados não voltam.
      expect(await screen(client, id)).toMatchObject({ can_apply: true, done: null, applied: 2, discarded: 0 });
      expect((await screen(client, id)).items.map((row) => row.product_id)).toEqual([withPmc.id]);
      await expectCode(client, () => apply(client, id, [{ product_id: prodA.id, price: 25 }]), 'FA637');
      await expectCode(client, () => apply(client, id, []), 'FA637');
      const audit = (await client.query("SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'prices_updated'", [id])).rows;
      expect(audit).toEqual([{ detail: { applied: 3, chosen: 2, scheduled_for: null } }]);
      // Estornada, as decisões caem e a atualização pode ser feita de novo no próximo lançamento.
      await reverse(client, id);
      expect((await client.query('SELECT count(*)::int AS n FROM v_purchase_price_decision WHERE invoice_id = $1', [id])).rows[0].n).toBe(0);
    });
  });

  it('a sugestão usa a margem de todas as filiais, não a própria da filial; só quem mexe em preço aplica; outro grupo não vê', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await client.query('SELECT app.set_product_pricing($1, NULL, 30, 4, NULL)', [prod.id]);
      expect(await pricing(client, prod.id)).toMatchObject({ margin_percent: '30.00', reference_cost: '4.000000' });
      await client.query('SELECT app.set_product_pricing($1, $2, 20, NULL, $3)', [prod.id, a.branch1.id, 'Filial mais barata']);
      expect(await pricing(client, prod.id)).toMatchObject({ margin_percent: '20.00', reference_cost: '4.000000' });
      const overview = (await client.query('SELECT app.product_pricing($1) AS p', [prod.id])).rows[0].p;
      expect(overview).toMatchObject({ can_edit: true, reference_branch_id: a.branchFree.id, network: { margin_percent: 30, reference_cost: 4 } });
      expect(overview.branches.find((row) => row.branch_id === a.branch1.id)).toMatchObject({ margin_percent: 20, reference_cost: 4, own: true });
      expect(overview.branches.find((row) => row.branch_id === a.branch2.id)).toMatchObject({ margin_percent: 30, reference_cost: 4, own: false });
      expect(overview.history.map((row) => row.reason)).toEqual(['FILIAL MAIS BARATA', null]);
      const id = await enter(client, prod, 1, 8);
      expect((await screen(client, id)).items[0]).toMatchObject({ margin_percent: 30, suggested_price: 11.43 });
      const family = (await client.query("SELECT app.create_product_group('price_family', $1) AS id", [`Família ${randomInt(1e9)}`])).rows[0].id;
      const member = await product(client, { priceFamilyId: family });
      const relative = await product(client, { priceFamilyId: family });
      await setPrice(client, relative.id, 15);
      const second = await enter(client, member, 1, 7);
      expect(await apply(client, second, [{ product_id: member.id, price: 11, family: false }])).toBe(1);
      expect(await priceAt(client, relative.id)).toBe(15);
      await client.query("SELECT set_config('app.user_id', $1, true)", [buyer.id]);
      expect((await screen(client, id)).can_apply).toBe(false);
      await expectCode(client, () => apply(client, id, []), 'FA002');
      await expectCode(client, () => client.query('SELECT app.set_product_pricing($1, NULL, 10, NULL, NULL)', [prod.id]), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => screen(client, id), 'FA006');
    });
  });
});

describe('atualização de preços: preço específico de filial', () => {
  const screen = (client, id) => client.query('SELECT app.purchase_price_update($1) AS p', [id]).then((r) => r.rows[0].p);
  const apply = (client, id, items) => client.query('SELECT app.apply_purchase_prices($1, $2::jsonb) AS r', [id, JSON.stringify(items)]).then((r) => r.rows[0].r.applied);
  const setPrice = (client, productId, price, branch = null) => client.query('SELECT app.set_product_price($1, $2, $3, $4)', [productId, branch, price, 'Tabela']);
  const priceAt = (client, productId, branch) => client.query('SELECT app.effective_price_at($1, $2, now()) AS p', [productId, branch.id]).then((r) => Number(r.rows[0].p));
  const enter = async (client, prod, value) => {
    const id = await invoiceFor(client, prod, { quantity: '1', productsValue: value.toFixed(2) }, { totals: { products: value.toFixed(2), invoice: value.toFixed(2) } });
    await post(client, id);
    return id;
  };

  it('a tela avisa as filiais com preço diferente; aplicar muda todas, também o custo e a margem', async () => {
    await asUser(a.admin.id, async (client) => {
      const family = (await client.query("SELECT app.create_product_group('price_family', $1) AS id", [`Família ${randomInt(1e9)}`])).rows[0].id;
      const keep = await product(client);
      const close = await product(client, { priceFamilyId: family });
      const relative = await product(client, { priceFamilyId: family });
      for (const prod of [keep, close, relative]) await setPrice(client, prod.id, 20);
      // Preço específico cadastrado à mão: na filial 2 (keep e o parente) e na própria filial da nota (close).
      await setPrice(client, keep.id, 17, a.branch2.id);
      await setPrice(client, close.id, 19, a.branch1.id);
      await setPrice(client, relative.id, 18, a.branch2.id);

      const first = await enter(client, keep, 10);
      const second = await enter(client, close, 10);
      const one = (await screen(client, first)).items[0];
      expect(one).toMatchObject({ network_price: 20, current_price: 20, exceptions: [{ branch_id: a.branch2.id, branch_name: a.branch2.name, price: 17 }] });
      const twoScreen = await screen(client, second);
      const two = twoScreen.items[0];
      expect(two).toMatchObject({ network_price: 20, current_price: 20, exceptions: [{ branch_id: a.branch1.id, price: 19 }] });
      expect(twoScreen.families[two.family.key].find((member) => member.product_id === relative.id)).toMatchObject({ product_id: relative.id, network_price: 20, exceptions: [{ branch_id: a.branch2.id, price: 18 }] });

      await expectCode(client, () => apply(client, first, [{ product_id: keep.id, price: 25, close_exceptions: 'sim' }]), 'FA637');
      // Muda todas, também a filial 2, que tinha preço próprio.
      await client.query('SELECT app.set_product_pricing($1, $2, 10, 3, NULL)', [keep.id, a.branch2.id]);
      expect(await apply(client, first, [{ product_id: keep.id, price: 25 }])).toBe(1);
      expect([await priceAt(client, keep.id, a.branch1), await priceAt(client, keep.id, a.branch2)]).toEqual([25, 25]);
      expect((await client.query('SELECT * FROM app.effective_pricing($1, $2)', [keep.id, a.branch2.id])).rows[0])
        .toEqual({ margin_percent: '60.00', reference_cost: '10.000000' });
      // Com a família, os parentes também mudam em todas.
      expect(await apply(client, second, [{ product_id: close.id, price: 26, family: true, close_exceptions: true }])).toBe(2);
      for (const prod of [close, relative]) {
        expect([await priceAt(client, prod.id, a.branch1), await priceAt(client, prod.id, a.branch2)]).toEqual([26, 26]);
      }
      expect((await client.query('SELECT app.price_exceptions($1) AS e', [close.id])).rows[0].e).toEqual([]);
      const closed = (await client.query('SELECT reason FROM product_price WHERE product_id = $1 AND branch_id = $2 AND price IS NULL', [close.id, a.branch1.id])).rows;
      expect(closed).toEqual([{ reason: expect.stringMatching(/^ENTRADA NF-E \d+ SÉRIE 1$/) }]);
    });
  });
});

describe('atualização de preços: pendências, margem, descarte e agendamento', () => {
  const screen = (client, id) => client.query('SELECT app.purchase_price_update($1) AS p', [id]).then((r) => r.rows[0].p);
  const decide = (client, id, items, schedule = null) =>
    client.query('SELECT app.apply_purchase_prices($1, $2::jsonb, $3::date) AS r', [id, JSON.stringify(items), schedule]).then((r) => r.rows[0].r);
  const discard = (client, id, ids) => client.query('SELECT app.discard_purchase_prices($1, $2::uuid[]) AS n', [id, ids]).then((r) => r.rows[0].n);
  const cancel = (client, id, productId) => client.query('SELECT app.cancel_purchase_price_schedule($1, $2)', [id, productId]);
  const pending = (client) => client.query('SELECT app.pending_purchase_prices() AS p', []).then((r) => r.rows[0].p);
  const setPrice = (client, productId, price) => client.query('SELECT app.set_product_price($1, NULL, $2, $3)', [productId, price, 'Tabela']);
  const priceAt = (client, productId) => client.query('SELECT app.effective_price_at($1, $2, now()) AS p', [productId, a.branch1.id]).then((r) => Number(r.rows[0].p));
  const pricing = (client, productId) => client.query('SELECT * FROM app.effective_pricing($1, $2)', [productId, a.branch1.id]).then((r) => r.rows[0]);
  const day = (client, plus) =>
    client.query("SELECT ((now() AT TIME ZONE 'America/Sao_Paulo')::date + $1::int)::text AS d", [plus]).then((r) => r.rows[0].d);
  /** Roda a rotina dos agendamentos (sem usuário) e volta ao usuário. */
  const worker = async (client, today, userId = a.admin.id) => {
    await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'prices', true)");
    const n = (await client.query('SELECT app.apply_scheduled_purchase_prices($1::date) AS n', [today])).rows[0].n;
    await client.query("SELECT set_config('app.worker', '', true)");
    await setUser(client, userId);
    return n;
  };
  const note = async (client, rows) => {
    const total = rows.reduce((sum, [, value]) => sum + value, 0).toFixed(2);
    const id = await importInvoice(client, invoice({
      items: rows.map(([prod, value], i) => item({ number: i + 1, barcode: prod.code, quantity: '1', productsValue: value.toFixed(2) })),
      totals: { products: total, invoice: total },
    }));
    await post(client, id);
    return id;
  };

  it('grava só os escolhidos com a margem digitada; descartado sai; pendências mostram a nota mais recente', async () => {
    await asUser(a.admin.id, async (client) => {
      const one = await product(client);
      const two = await product(client);
      const three = await product(client);
      for (const prod of [one, two, three]) await setPrice(client, prod.id, 20);
      const id = await note(client, [[one, 12], [two, 8], [three, 6]]);
      expect((await screen(client, id)).items.map((row) => row.product_id)).toEqual([one.id, two.id, three.id]);

      // Margem fora de 0 a 99,99 ou em texto: recusa.
      await expectCode(client, () => decide(client, id, [{ product_id: two.id, price: 10, margin: 100 }]), 'FA637');
      await expectCode(client, () => decide(client, id, [{ product_id: two.id, price: 10, margin: '20' }]), 'FA637');
      // Só o escolhido: preço da rede e a margem digitada no cadastro da filial.
      expect(await decide(client, id, [{ product_id: one.id, price: 15, margin: 20 }])).toEqual({ applied: 1, scheduled: 0 });
      expect(await priceAt(client, one.id)).toBe(15);
      expect(await pricing(client, one.id)).toMatchObject({ margin_percent: '20.00', reference_cost: '12.000000' });
      expect([await priceAt(client, two.id), await priceAt(client, three.id)]).toEqual([20, 20]);

      // Descartado: sai das pendências sem mudar o preço; não descarta de novo.
      expect(await discard(client, id, [two.id])).toBe(1);
      await expectCode(client, () => discard(client, id, [two.id]), 'FA637');
      expect(await priceAt(client, two.id)).toBe(20);
      const s = await screen(client, id);
      expect(s).toMatchObject({ applied: 1, discarded: 1, can_apply: true });
      expect(s.items.map((row) => row.product_id)).toEqual([three.id]);

      // Pendências: o que sobrou, com a nota; uma nota mais nova do mesmo produto fica no lugar.
      const mine = (list) => list.items.filter((row) => [one.id, two.id, three.id].includes(row.product_id));
      expect(mine(await pending(client))).toEqual([expect.objectContaining({ product_id: three.id, invoice_id: id, branch_name: a.branch1.name })]);
      const newer = await note(client, [[three, 7]]);
      expect(mine(await pending(client))).toEqual([expect.objectContaining({ product_id: three.id, invoice_id: newer })]);
      // Aplicado na nota mais nova, a pendência da nota antiga não volta.
      expect(await decide(client, newer, [{ product_id: three.id, price: 9 }])).toEqual({ applied: 1, scheduled: 0 });
      expect(mine(await pending(client))).toEqual([]);

      // Quem não mexe em preço não descarta; outro grupo não vê as pendências daqui.
      await setUser(client, buyer.id);
      await expectCode(client, () => discard(client, id, [three.id]), 'FA002');
      expect((await pending(client)).can_apply).toBe(false);
      await setUser(client, b.admin.id);
      expect(mine(await pending(client))).toEqual([]);
    });
  });

  it('agenda para outro dia: aplica às 0h do dia em nome de quem agendou; cancelar volta a pendência', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await setPrice(client, prod.id, 20);
      const id = await note(client, [[prod, 10]]);
      const [today, tomorrow] = [await day(client, 0), await day(client, 1)];
      // Hoje ou passado não agenda.
      await expectCode(client, () => decide(client, id, [{ product_id: prod.id, price: 22 }], today), 'FA637');
      expect(await decide(client, id, [{ product_id: prod.id, price: 22, margin: 54.55 }], tomorrow)).toEqual({ applied: 0, scheduled: 1 });
      expect(await priceAt(client, prod.id)).toBe(20);
      expect((await screen(client, id)).items[0].decision).toMatchObject({ status: 'scheduled', price: 22, scheduled_for: tomorrow, by: a.admin.name });
      await expectCode(client, () => decide(client, id, [{ product_id: prod.id, price: 23 }]), 'FA637');

      // Cancelar: volta a ficar pendente; cancelar de novo não acha.
      await cancel(client, id, prod.id);
      expect((await screen(client, id)).items[0].decision).toBeNull();
      await expectCode(client, () => cancel(client, id, prod.id), 'FA006');
      await decide(client, id, [{ product_id: prod.id, price: 22, margin: 54.55 }], tomorrow);

      // A rotina só roda como rotina; antes do dia não aplica; no dia aplica com o usuário que agendou.
      await expectCode(client, () => client.query('SELECT app.apply_scheduled_purchase_prices($1::date)', [tomorrow]), 'FA002');
      expect(await worker(client, today)).toBe(0);
      expect(await priceAt(client, prod.id)).toBe(20);
      expect(await worker(client, tomorrow)).toBeGreaterThanOrEqual(1);
      expect(await priceAt(client, prod.id)).toBe(22);
      expect(await pricing(client, prod.id)).toMatchObject({ margin_percent: '54.55', reference_cost: '10.000000' });
      const last = (await client.query('SELECT updated_by FROM product_price WHERE product_id = $1 AND branch_id IS NULL ORDER BY created_at DESC, id DESC LIMIT 1', [prod.id])).rows[0];
      expect(last.updated_by).toBe(a.admin.id);
      expect(await screen(client, id)).toMatchObject({ applied: 1, items: [] });
    });
  });
});

describe('custo médio no caixa', () => {
  const pdvData = async (client, productId, branchId = a.branch1.id) =>
    (await client.query('SELECT data FROM app.pdv_product_data($1, $2)', [branchId, [productId]])).rows[0].data;
  const marked = (client, productId, branchId) =>
    client.query(
      "SELECT count(*)::int AS n FROM sync_change WHERE entity = 'product' AND entity_id = $1 AND branch_id = $2 AND deleted_at IS NULL",
      [productId, branchId],
    ).then((r) => r.rows[0].n);

  it('desce com o produto, só o da filial, e o produto desce de novo quando o custo muda', async () => {
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const prod = await product(client);
      expect((await pdvData(client, prod.id)).average_cost).toBeNull();
      // A marca do cadastro sai (exclusão lógica, na transação de teste que é desfeita): sobra só a da entrada.
      await client.query('UPDATE sync_change SET deleted_at = now() WHERE entity_id = $1', [prod.id]);
      const id = await invoiceFor(client, prod);
      await post(client, id);
      expect((await pdvData(client, prod.id)).average_cost).toBe(10.5);
      expect(await marked(client, prod.id, a.branch1.id)).toBe(1);
      // Outra filial não tem custo do produto.
      expect((await pdvData(client, prod.id, a.branch2.id))?.average_cost ?? null).toBeNull();
      expect(await marked(client, prod.id, a.branch2.id)).toBe(0);
      // Estorno da primeira entrada: o produto volta a não ter custo.
      await reverse(client, id);
      expect((await pdvData(client, prod.id)).average_cost).toBeNull();
    });
  });
});

describe('conferência com leitor: contagem em unidades de estoque e fracionamento', () => {
  const checkin = (client, id) => client.query('SELECT app.purchase_checkin($1) AS c', [id]).then((r) => r.rows[0].c);
  const submit = (client, id, counts) => client.query('SELECT app.submit_purchase_checkin($1, $2::jsonb) AS r', [id, JSON.stringify(counts)]).then((r) => r.rows[0].r);
  const accept = (client, id) => client.query('SELECT app.accept_purchase_checkin($1, $2)', [id, 'Faltou meia caixa']);
  const setFraction = (client, itemId, fraction) => client.query('SELECT app.set_purchase_item_fraction($1, $2)', [itemId, fraction]);
  const directPost = (client, id) => client.query('SELECT app.confirm_purchase_payable($1, NULL)', [id]);
  const supplierFraction = (client, itemId) => client.query(
    'SELECT ps.fraction_quantity FROM purchase_invoice_item it JOIN product_supplier ps ON ps.id = it.product_supplier_id WHERE it.id = $1', [itemId],
  ).then((r) => r.rows[0].fraction_quantity);

  it('caixa com 10: conta 20 unidades e bate; a tela traz fracionamento, códigos e lotes, sem a quantidade', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 10 });
      const id = await invoiceFor(client, prod, { quantity: '2', productsValue: '20.00' });
      const [it] = await itemsOf(client, id);
      const before = await checkin(client, id);
      expect(before.can_edit_fraction).toBe(true);
      expect(before.items[0]).toMatchObject({ fraction: 10, fraction_editable: true, barcodes: [prod.code], batch_required: false });
      for (const key of ['invoice_quantity', 'invoice_stock', 'counted_stock', 'divergent', 'batches']) expect(before.items[0]).not.toHaveProperty(key);
      // O formato antigo (na unidade da nota) não vale mais; casas demais também não.
      await expectCode(client, () => submit(client, id, [{ item_id: it.id, quantity: 2 }]), 'FA629');
      await expectCode(client, () => submit(client, id, [{ item_id: it.id, stock_quantity: 20.0001 }]), 'FA629');
      await expectCode(client, () => submit(client, id, [{ item_id: it.id, stock_quantity: '20' }]), 'FA629');
      // 2 unidades da nota contadas como 2: não bate (são 20 unidades).
      expect((await submit(client, id, [{ item_id: it.id, stock_quantity: 2 }])).status).toBe('divergent');
      expect(await submit(client, id, [{ item_id: it.id, stock_quantity: 20 }])).toEqual({ status: 'done', attempt: 2, divergent: [] });
      const done = await checkin(client, id);
      expect(done.can_edit_fraction).toBe(false);
      expect(done.items[0]).toMatchObject({ invoice_quantity: 2, counted_quantity: 2, invoice_stock: 20, counted_stock: 20, divergent: false });
      const row = (await client.query('SELECT fraction, invoice_stock, counted_stock FROM purchase_checkin_count WHERE item_id = $1 AND attempt = 2', [it.id])).rows[0];
      expect(row).toEqual({ fraction: '10.000', invoice_stock: '20.000', counted_stock: '20.000' });
      // Terminada, o fracionamento não muda mais.
      await expectCode(client, () => setFraction(client, it.id, 12), 'FA630');
      await directPost(client, id);
      expect(await stockOf(client, prod.id)).toBe('20.000');
    });
  });

  it('faltou meia caixa: entra o contado exato; a falta vai em caixa, com o valor na proporção; lotes na unidade da nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 10 });
      await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
      const id = await invoiceFor(client, prod, {
        quantity: '2', productsValue: '20.00', batches: [{ number: 'L7', quantity: '2', expiresOn: '2029-06-01' }],
      });
      const [it] = await itemsOf(client, id);
      expect((await checkin(client, id)).items[0]).toMatchObject({
        batch_required: true, batches: [{ number: 'L7', expires_on: '2029-06-01' }],
      });
      // Com a conferência por terminar, a quantidade do lote não aparece (revelaria a da nota).
      expect((await checkin(client, id)).items[0].batches[0]).not.toHaveProperty('quantity');
      expect((await submit(client, id, [{ item_id: it.id, stock_quantity: 15 }])).status).toBe('divergent');
      await accept(client, id);
      const accepted = await checkin(client, id);
      expect(accepted.items[0]).toMatchObject({ invoice_stock: 20, counted_stock: 15, counted_quantity: 1.5, divergent: true });
      expect(accepted.shortages).toEqual([{ item_number: 1, description: 'ITEM DE TESTE', quantity: 0.5, value: 5, status: 'pending' }]);
      expect(accepted.items[0].batches).toEqual([{ number: 'L7', quantity: 2, expires_on: '2029-06-01' }]);
      // Os lotes do XML somam 2 caixas; entraram 1,5.
      expect((await posting(client, id))[0]).toMatchObject({ batch_status: 'mismatch', stock_quantity: '15.000' });
      await setBatches(client, it.id, [{ number: 'L7', quantity: '1.5', expiresOn: '2029-06-01' }]);
      expect((await posting(client, id))[0]).toMatchObject({ batch_status: 'ok' });
      await directPost(client, id);
      expect(await stockOf(client, prod.id)).toBe('15.000');
      // O custo por unidade continua o da nota: R$ 20 ÷ 20 unidades.
      expect(Number(await averageCost(client, prod.id))).toBe(1);
    });
  });

  it('fracionamento de 3: 10 unidades contadas entram 10, com os lotes dentro do arredondamento', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 3 });
      await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
      const id = await invoiceFor(client, prod, { quantity: '4', productsValue: '12.00', batches: [{ number: 'T3', quantity: '4', expiresOn: '2029-06-01' }] });
      const [it] = await itemsOf(client, id);
      await submit(client, id, [{ item_id: it.id, stock_quantity: 10 }]);
      await accept(client, id);
      expect((await checkin(client, id)).items[0]).toMatchObject({ counted_quantity: 3.3333, counted_stock: 10 });
      await setBatches(client, it.id, [{ number: 'T3', quantity: '3.333', expiresOn: '2029-06-01' }]);
      expect((await posting(client, id))[0]).toMatchObject({ batch_status: 'ok', stock_quantity: '10.000' });
      await setBatches(client, it.id, [{ number: 'T3', quantity: '3.3', expiresOn: '2029-06-01' }]);
      expect((await posting(client, id))[0]).toMatchObject({ batch_status: 'mismatch' });
      await setBatches(client, it.id, [{ number: 'T3', quantity: '3.333', expiresOn: '2029-06-01' }]);
      await directPost(client, id);
      expect(await stockOf(client, prod.id)).toBe('10.000');
      expect((await client.query('SELECT sum(quantity)::text AS q FROM stock_movement WHERE purchase_invoice_item_id = $1', [it.id])).rows[0].q).toBe('10.000');
    });
  });

  it('muda o fracionamento na conferência: grava no vínculo do fornecedor, audita e a contagem compara com o novo', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '2', productsValue: '20.00' });
      const [it] = await itemsOf(client, id);
      expect((await checkin(client, id)).items[0].fraction).toBe(1);
      // Contou 24 com o fracionamento 1: divergente; ainda dá para mudar.
      expect((await submit(client, id, [{ item_id: it.id, stock_quantity: 24 }])).status).toBe('divergent');
      for (const bad of [0, -1, 12.0001, 10000000, null]) await expectCode(client, () => setFraction(client, it.id, bad), 'FA668');
      await setFraction(client, it.id, 12);
      expect(await supplierFraction(client, it.id)).toBe('12.000');
      expect((await checkin(client, id)).items[0].fraction).toBe(12);
      // Mesmo valor: nada muda, nada é auditado de novo.
      await setFraction(client, it.id, 12);
      const audits = (await client.query("SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'fraction_changed'", [id])).rows;
      expect(audits.map((row) => row.detail)).toEqual([{ item_number: 1, description: 'ITEM DE TESTE', from: 1, to: 12, before_posting: true }]);
      expect(await submit(client, id, [{ item_id: it.id, stock_quantity: 24 }])).toEqual({ status: 'done', attempt: 2, divergent: [] });
      await directPost(client, id);
      expect(await stockOf(client, prod.id)).toBe('24.000');
    });
  });

  it('fracionamento: só quem liga códigos de fornecedor muda; nota lançada, item sem vínculo e outro grupo não', async () => {
    const { rows: [role] } = await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id", [a.group.id, `Conferente ${randomBytes(3).toString('hex')}`]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('purchases.view', 'purchases.checkin')", [role.id]);
    const { rows: [counter] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, 'Conferente']);
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [counter.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [counter.id, role.id, a.branch1.id]);
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '1', productsValue: '10.00' });
      const [it] = await itemsOf(client, id);
      // Quem só vê compras e confere: vê o fracionamento, não muda.
      await client.query("SELECT set_config('app.user_id', $1, true)", [counter.id]);
      expect((await checkin(client, id)).can_edit_fraction).toBe(false);
      await expectCode(client, () => setFraction(client, it.id, 5), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => setFraction(client, it.id, 5), 'FA006');
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      // Item sem produto: sem vínculo do fornecedor.
      const loose = await importInvoice(client, invoice());
      const [looseItem] = await itemsOf(client, loose);
      expect((await checkin(client, loose)).items[0]).toMatchObject({ fraction_editable: false });
      await expectCode(client, () => setFraction(client, looseItem.id, 5), 'FA628');
      await postInvoice(client, id);
      await expectCode(client, () => setFraction(client, it.id, 5), 'FA630');
    });
  });
});

describe('conferência com cores: comparação sem revelar a quantidade', () => {
  const compare = (client, itemId, quantity) => client.query('SELECT app.purchase_checkin_compare($1, $2) AS r', [itemId, quantity]).then((r) => r.rows[0].r);
  const submit = (client, id, counts) => client.query('SELECT app.submit_purchase_checkin($1, $2::jsonb) AS r', [id, JSON.stringify(counts)]).then((r) => r.rows[0].r);

  it('abaixo, confere e passou, pelo fracionamento de agora; os lotes (com as quantidades) só quando confere', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 10 });
      await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
      const id = await invoiceFor(client, prod, {
        quantity: '2', productsValue: '20.00',
        batches: [{ number: 'B2', quantity: '1.5', expiresOn: '2029-07-01' }, { number: 'B1', quantity: '0.5', expiresOn: '2029-06-01' }],
      });
      const [it] = await itemsOf(client, id);
      expect(await compare(client, it.id, 0)).toEqual({ status: 'under' });
      expect(await compare(client, it.id, 19.999)).toEqual({ status: 'under' });
      expect(await compare(client, it.id, 20.001)).toEqual({ status: 'over' });
      expect(await compare(client, it.id, 20)).toEqual({
        status: 'match',
        batches: [
          { number: 'B1', quantity: 0.5, expires_on: '2029-06-01', manufactured_on: null },
          { number: 'B2', quantity: 1.5, expires_on: '2029-07-01', manufactured_on: null },
        ],
      });
      // Lotes trocados: os antigos (apagados) não voltam.
      await setBatches(client, it.id, [{ number: 'B9', quantity: '2', expiresOn: '2029-08-01' }]);
      expect((await compare(client, it.id, 20)).batches).toEqual([{ number: 'B9', quantity: 2, expires_on: '2029-08-01', manufactured_on: null }]);
      for (const bad of [-1, 20.0001, 100000000, null]) await expectCode(client, () => compare(client, it.id, bad), 'FA629');
      // Comparar não grava contagem.
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_checkin WHERE invoice_id = $1', [id])).rows[0].n).toBe(0);
      // Fracionamento corrigido: compara com o novo.
      await client.query('SELECT app.set_purchase_item_fraction($1, 12)', [it.id]);
      expect((await compare(client, it.id, 20)).status).toBe('under');
      expect((await compare(client, it.id, 24)).status).toBe('match');
      // Divergente ainda compara; terminada, não.
      expect((await submit(client, id, [{ item_id: it.id, stock_quantity: 20 }])).status).toBe('divergent');
      expect((await compare(client, it.id, 24)).status).toBe('match');
      expect((await submit(client, id, [{ item_id: it.id, stock_quantity: 24 }])).status).toBe('done');
      await expectCode(client, () => compare(client, it.id, 24), 'FA630');
    });
  });

  it('sem lotes, confere com a lista vazia; só quem confere, do grupo, com a nota pronta', async () => {
    const roleWith = async (codes) => {
      const { rows: [role] } = await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Papel ${randomBytes(3).toString('hex')}`]);
      await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY($2)', [role.id, codes]);
      const { rows: [user] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, 'Usuário de teste']);
      await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
      await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
      return user.id;
    };
    const counter = await roleWith(['purchases.checkin']);
    const viewer = await roleWith(['purchases.view']);
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '3', productsValue: '30.00' });
      const [it] = await itemsOf(client, id);
      await client.query("SELECT set_config('app.user_id', $1, true)", [counter]);
      expect(await compare(client, it.id, 3)).toEqual({ status: 'match', batches: [] });
      await client.query("SELECT set_config('app.user_id', $1, true)", [viewer]);
      await expectCode(client, () => compare(client, it.id, 3), 'FA002');
      await client.query("SELECT set_config('app.user_id', $1, true)", [b.admin.id]);
      await expectCode(client, () => compare(client, it.id, 3), 'FA006');
      await client.query("SELECT set_config('app.user_id', $1, true)", [a.admin.id]);
      const loose = await importInvoice(client, invoice());
      const [looseItem] = await itemsOf(client, loose);
      await expectCode(client, () => compare(client, looseItem.id, 1), 'FA628');
    });
  });
});

describe('conferência com leitor: arredondamentos', () => {
  const checkin = (client, id) => client.query('SELECT app.purchase_checkin($1) AS c', [id]).then((r) => r.rows[0].c);
  const submit = (client, id, counts) => client.query('SELECT app.submit_purchase_checkin($1, $2::jsonb) AS r', [id, JSON.stringify(counts)]).then((r) => r.rows[0].r);
  const accept = (client, id) => client.query('SELECT app.accept_purchase_checkin($1, $2)', [id, 'Diferença na contagem']);
  const directPost = (client, id) => client.query('SELECT app.confirm_purchase_payable($1, NULL)', [id]);

  it('fracionamento de 20 mil: uma unidade a menos não bate, e entra exatamente o contado', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '1', productsValue: '20000.00' });
      const [it] = await itemsOf(client, id);
      await client.query('SELECT app.set_purchase_item_fraction($1, 20000)', [it.id]);
      // 19.999 unidades: na unidade da nota arredonda para 1, mas no estoque falta 1.
      expect((await submit(client, id, [{ item_id: it.id, stock_quantity: 19999 }])).status).toBe('divergent');
      const blind = await checkin(client, id);
      expect(blind.items[0].divergent).toBe(true);
      for (const key of ['invoice_quantity', 'invoice_stock', 'counted_stock', 'counted_quantity']) expect(blind.items[0]).not.toHaveProperty(key);
      await accept(client, id);
      await directPost(client, id);
      expect(await stockOf(client, prod.id)).toBe('19999.000');
      // A contagem gravada não muda (as colunas novas estão no gatilho de imutáveis).
      const { rows: [trigger] } = await ownerPool.query(
        "SELECT pg_get_triggerdef(t.oid) AS def FROM pg_trigger t WHERE t.tgrelid = 'public.purchase_checkin_count'::regclass AND t.tgname = 'block_immutable_columns'",
      );
      for (const column of ['fraction', 'invoice_stock', 'counted_stock', 'counted_quantity']) expect(trigger.def).toContain(`'${column}'`);
    });
  });

  it('a falta é contada no estoque: valor na proporção das unidades, não da caixa arredondada', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 3 });
      const id = await invoiceFor(client, prod, { quantity: '4', productsValue: '120000.00' });
      const [it] = await itemsOf(client, id);
      await submit(client, id, [{ item_id: it.id, stock_quantity: 10 }]);
      await accept(client, id);
      // Faltaram 2 de 12 unidades: 1/6 de R$ 120.000 = R$ 20.000,00 (pela caixa arredondada daria 20.002,50).
      expect((await checkin(client, id)).shortages).toEqual([{ item_number: 1, description: 'ITEM DE TESTE', quantity: 0.6667, value: 20000, status: 'pending' }]);
    });
  });
});

describe('NCM e nome no fornecedor pela nota de compra', () => {
  const productRow = (client, id) => client.query('SELECT own_ncm FROM product WHERE id = $1', [id]).then((r) => r.rows[0]);
  const supplierCodes = (client, productId) =>
    client.query('SELECT supplier_code, supplier_description FROM v_product_supplier WHERE product_id = $1 ORDER BY supplier_code', [productId])
      .then((r) => r.rows);

  it('nota lançada dá o NCM do item ao produto sem NCM; NCM existente, zerado ou nota não lançada não mudam', async () => {
    await asUser(a.admin.id, async (client) => {
      const empty = await product(client);
      const zeroed = await product(client);
      const id = await importInvoice(client, invoice({
        items: [
          item({ number: 1, barcode: empty.code, ncm: '30049099' }),
          item({ number: 2, barcode: zeroed.code, ncm: '00000000' }),
        ],
        totals: { products: '42.00', invoice: '42.00' },
      }));
      expect((await productRow(client, empty.id)).own_ncm).toBeNull();
      await post(client, id);
      expect((await productRow(client, empty.id)).own_ncm).toBe('30049099');
      expect((await productRow(client, zeroed.id)).own_ncm).toBeNull();

      // Produto que já tem NCM não muda com a nota seguinte.
      await post(client, await invoiceFor(client, empty, { ncm: '33049990' }));
      expect((await productRow(client, empty.id)).own_ncm).toBe('30049099');
    });
  });

  it('o código no fornecedor guarda o nome do produto na nota; a nota mais nova atualiza, a mais velha não', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const emitterCnpj = cnpj();
      const code = `C-${randomBytes(3).toString('hex')}`;
      const first = await invoiceFor(client, prod, { supplierCode: code, description: 'DIPIRONA 500MG CX 20' }, { emitterCnpj });
      await post(client, first);
      expect(await supplierCodes(client, prod.id)).toEqual([{ supplier_code: code, supplier_description: 'DIPIRONA 500MG CX 20' }]);

      await invoiceFor(client, prod, { supplierCode: code, description: 'DIPIRONA 500 MG C/20 COMP' }, {
        emitterCnpj, issuedAt: '2026-11-25T10:00:00-03:00', authorizedAt: '2026-11-25T10:00:05-03:00',
      });
      expect((await supplierCodes(client, prod.id))[0].supplier_description).toBe('DIPIRONA 500 MG C/20 COMP');

      await invoiceFor(client, prod, { supplierCode: code, description: 'NOME ANTIGO' }, {
        emitterCnpj, issuedAt: '2026-10-01T10:00:00-03:00', authorizedAt: '2026-10-01T10:00:05-03:00',
      });
      expect((await supplierCodes(client, prod.id))[0].supplier_description).toBe('DIPIRONA 500 MG C/20 COMP');
    });
  });
});

describe('pesquisa de produto com agrupamento e estoque', () => {
  it('traz departamento, categoria, subcategoria, grupos e o estoque; sem permissão de estoque, vazio', async () => {
    const { rows: [role] } = await ownerPool.query(
      'INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Consulta ${randomBytes(3).toString('hex')}`],
    );
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'products.view'", [role.id]);
    const { rows: [viewer] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Consulta de produtos']);
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [viewer.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [viewer.id, role.id, a.branch1.id]);
    const name = `Pesquisa ${randomBytes(4).toString('hex')}`;
    await asUser(a.admin.id, async (client) => {
      const one = async (sql, params) => (await client.query(sql, params)).rows[0].id;
      const dep = await one('SELECT app.create_product_category(NULL, $1) AS id', [`Dep ${name}`]);
      const cat = await one('SELECT app.create_product_category($1, $2) AS id', [dep, `Cat ${name}`]);
      const sub = await one('SELECT app.create_product_category($1, $2) AS id', [cat, `Sub ${name}`]);
      const family = await one("SELECT app.create_product_group('price_family', $1) AS id", [`Família ${name}`]);
      const pricing = await one("SELECT app.create_product_group('pricing', $1) AS id", [`Preço ${name}`]);
      const commission = await one("SELECT app.create_product_group('commission', $1) AS id", [`Comissão ${name}`]);
      const prod = await product(client, {
        displayName: name, categoryId: sub, priceFamilyId: family, pricingGroupId: pricing, commissionGroupId: commission,
      });
      await post(client, await invoiceFor(client, prod));

      const { rows } = await client.query('SELECT * FROM app.search_products($1)', [name]);
      const found = rows.find((row) => row.id === prod.id);
      expect(found).toMatchObject({
        department: `Dep ${name}`.toUpperCase(), category: `Cat ${name}`.toUpperCase(), subcategory: `Sub ${name}`.toUpperCase(),
        price_family: `Família ${name}`.toUpperCase(), pricing_group: `Preço ${name}`.toUpperCase(), commission_group: `Comissão ${name}`.toUpperCase(), stock: '2.000',
      });

      // Quem vê produtos mas não vê estoque: a coluna vem vazia.
      await setUser(client, viewer.id);
      const asBuyer = (await client.query('SELECT * FROM app.search_products($1)', [name])).rows.find((row) => row.id === prod.id);
      expect(asBuyer.stock).toBeNull();
    });
  });
});

describe('conferência pela quantidade da nota e em grupo', () => {
  const checkin = (client, id) => client.query('SELECT app.purchase_checkin($1) AS c', [id]).then((r) => r.rows[0].c);
  const byInvoice = (client, ids) => client.query('SELECT app.submit_purchase_checkin_by_invoice($1) AS r', [ids]).then((r) => r.rows[0].r);
  const group = (client, ids) => client.query('SELECT app.purchase_checkin_group($1) AS g', [ids]).then((r) => r.rows[0].g);
  const submitGroup = (client, ids, counts) =>
    client.query('SELECT app.submit_purchase_checkin_group($1, $2::jsonb) AS r', [ids, JSON.stringify(counts)]).then((r) => r.rows[0].r);
  const compare = (client, ids, productId, quantity) =>
    client.query('SELECT app.purchase_checkin_group_compare($1, $2, $3) AS r', [ids, productId, quantity]).then((r) => r.rows[0].r);
  const lastCounts = (client, id) =>
    client.query(
      `SELECT it.item_number, c.counted_stock::float8 AS counted, c.invoice_stock::float8 AS expected
         FROM purchase_checkin k JOIN purchase_checkin_count c ON c.checkin_id = k.id AND c.attempt = k.attempts
         JOIN purchase_invoice_item it ON it.id = c.item_id
        WHERE k.invoice_id = $1 ORDER BY it.item_number`, [id],
    ).then((r) => r.rows);
  const numberOf = (client, id) => client.query('SELECT number FROM purchase_invoice WHERE id = $1', [id]).then((r) => Number(r.rows[0].number));
  /** Três notas do mesmo fornecedor: A em todas (2, 3 e 1 caixas) e B só na segunda (4 caixas). Em ordem de número. */
  async function threeInvoices(client) {
    const emitterCnpj = cnpj();
    const prodA = await product(client);
    const prodB = await product(client);
    const base = randomInt(1, 900_000_000);
    const make = (number, items) => {
      const data = invoice({ emitterCnpj, items, totals: { products: '51.00', invoice: '51.00' } });
      return importInvoice(client, { ...data, number, accessKey: accessKey(emitterCnpj, number) });
    };
    const first = await make(base, [item({ barcode: prodA.code, quantity: '2.0000' })]);
    const second = await make(base + 1, [
      item({ barcode: prodA.code, quantity: '3.0000' }),
      item({ number: 2, barcode: prodB.code, quantity: '4.0000', productsValue: '30.00' }),
    ]);
    const third = await make(base + 2, [item({ barcode: prodA.code, quantity: '1.0000' })]);
    return { emitterCnpj, prodA, prodB, first, second, third, ids: [third, first, second] };
  }

  it('confere pela quantidade da nota sem contar, com a permissão própria, e registra na conferência e na auditoria', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '2.0000' });
      expect(await checkin(client, id)).toMatchObject({ can_fill: true, by_invoice: null, grouped: false });
      // O comprador (liga produtos, mas não confere) não pode; o gerente pode, sem a permissão da contagem.
      await setUser(client, buyer.id);
      expect((await checkin(client, id)).can_fill).toBe(false);
      await expectCode(client, () => byInvoice(client, [id]), 'FA002');
      await setUser(client, manager.id);
      expect(await checkin(client, id)).toMatchObject({ can_fill: true, can_count: false });
      // O fracionamento corrigido antes vale na conferência: 2 caixas de 12.
      const [it] = await itemsOf(client, id);
      await client.query('SELECT app.set_purchase_item_fraction($1, 12)', [it.id]);
      const result = await byInvoice(client, [id]);
      expect(result).toMatchObject({ group: null, invoices: [{ id, status: 'done', divergent: 0 }] });
      expect(await lastCounts(client, id)).toEqual([{ item_number: 1, counted: 24, expected: 24 }]);
      expect(await checkin(client, id)).toMatchObject({ status: 'done', by_invoice: true, grouped: false, counted_by: 'GERENTE LANÇAMENTO' });
      const audit = (await client.query("SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'checkin_counted'", [id])).rows;
      expect(audit).toEqual([{ detail: { attempt: 1, status: 'done', divergent_items: 0, by_invoice: true } }]);
      // Conferência terminada não muda; nota com produto sem ligação não entra.
      await expectCode(client, () => byInvoice(client, [id]), 'FA630');
      await setUser(client, a.admin.id);
      const loose = await importInvoice(client, invoice());
      await expectCode(client, () => byInvoice(client, [loose]), 'FA628');
      await expectCode(client, () => byInvoice(client, []), 'FA589');
      // Depois de uma contagem que não bateu, a conferência pela nota fecha a divergência.
      const other = await invoiceFor(client, prod, { quantity: '2.0000' });
      const [otherItem] = await itemsOf(client, other);
      await client.query('SELECT app.submit_purchase_checkin($1, $2::jsonb)', [other, JSON.stringify([{ item_id: otherItem.id, stock_quantity: 1 }])]);
      expect(await checkin(client, other)).toMatchObject({ status: 'divergent', by_invoice: false });
      await byInvoice(client, [other]);
      expect(await checkin(client, other)).toMatchObject({ status: 'done', attempts: 2, by_invoice: true });
    });
  });

  it('sugere as quantidades da nota sem gravar; Finalizar grava o revisado, como conferência pela nota', async () => {
    const suggest = (client, ids) => client.query('SELECT app.purchase_checkin_suggestion($1) AS r', [ids]).then((r) => r.rows[0].r);
    const finish = (client, ids, counts) =>
      client.query('SELECT app.submit_purchase_checkin_suggested($1, $2::jsonb) AS r', [ids, JSON.stringify(counts)]).then((r) => r.rows[0].r);
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const id = await invoiceFor(client, prod, { quantity: '2.0000' });
      const [it] = await itemsOf(client, id);
      // Só quem confere pela nota recebe a sugestão.
      await setUser(client, buyer.id);
      await expectCode(client, () => suggest(client, [id]), 'FA002');
      await expectCode(client, () => finish(client, [id], []), 'FA002');
      await setUser(client, b.admin.id);
      await expectCode(client, () => suggest(client, [id]), 'FA006');
      await setUser(client, manager.id);
      await client.query('SELECT app.set_purchase_item_fraction($1, 12)', [it.id]);
      expect(await suggest(client, [id])).toEqual({ lines: [{ id: it.id, stock_quantity: 24 }] });
      // A sugestão não grava nada.
      expect(await checkin(client, id)).toMatchObject({ status: null, attempts: null });
      await expectCode(client, () => finish(client, [id], [{ item_id: it.id, stock_quantity: 'x' }]), 'FA629');
      // Revisado com 1 a menos: não bate e segue para a recontagem ou o aceite.
      expect(await finish(client, [id], [{ item_id: it.id, stock_quantity: 23 }])).toMatchObject({ status: 'divergent', attempt: 1 });
      expect(await checkin(client, id)).toMatchObject({ status: 'divergent', by_invoice: true });
      expect(await finish(client, [id], [{ item_id: it.id, stock_quantity: 24 }])).toMatchObject({ status: 'done', attempt: 2 });
      expect(await lastCounts(client, id)).toEqual([{ item_number: 1, counted: 24, expected: 24 }]);
      expect(await checkin(client, id)).toMatchObject({ status: 'done', by_invoice: true, counted_by: 'GERENTE LANÇAMENTO' });
      // Terminada: nem sugere nem finaliza de novo.
      await expectCode(client, () => suggest(client, [id]), 'FA630');
      await expectCode(client, () => finish(client, [id], [{ item_id: it.id, stock_quantity: 24 }]), 'FA630');
      await setUser(client, a.admin.id);
      const loose = await importInvoice(client, invoice());
      await expectCode(client, () => suggest(client, [loose]), 'FA628');
      await expectCode(client, () => suggest(client, []), 'FA589');

      // Grupo: a sugestão vem somada por produto; Finalizar reparte como a contagem do grupo.
      const { prodA, prodB, first, second, third, ids } = await threeInvoices(client);
      await setUser(client, manager.id);
      const lines = (await suggest(client, ids)).lines;
      expect(lines).toHaveLength(2);
      expect(lines).toEqual(expect.arrayContaining([{ id: prodA.id, stock_quantity: 6 }, { id: prodB.id, stock_quantity: 4 }]));
      const result = await finish(client, ids, [{ product_id: prodA.id, stock_quantity: 5 }, { product_id: prodB.id, stock_quantity: 4 }]);
      expect(result.invoices.map((row) => [row.id, row.status])).toEqual([[first, 'done'], [second, 'done'], [third, 'divergent']]);
      expect(await checkin(client, third)).toMatchObject({ status: 'divergent', by_invoice: true, grouped: true });
    });
  });

  it('o grupo só aceita notas do mesmo fornecedor e da mesma filial, com os produtos ligados e sem conferência terminada', async () => {
    await asUser(a.admin.id, async (client) => {
      const { prodA, first, second, third, ids } = await threeInvoices(client);
      await expectCode(client, () => group(client, [first]), 'FA589');
      await expectCode(client, () => group(client, [first, first]), 'FA589');
      await expectCode(client, () => group(client, null), 'FA589');
      // Outro fornecedor.
      const stranger = await invoiceFor(client, prodA);
      await expectCode(client, () => group(client, [first, stranger]), 'FA588');
      await expectCode(client, () => submitGroup(client, [first, stranger], []), 'FA588');
      await expectCode(client, () => byInvoice(client, [first, stranger]), 'FA588');
      // Produto sem ligação.
      const { rows: [{ emitter_cnpj: emitterCnpj }] } = await client.query('SELECT emitter_cnpj FROM purchase_invoice WHERE id = $1', [first]);
      const loose = await importInvoice(client, invoice({ emitterCnpj }));
      await expectCode(client, () => group(client, [first, loose]), 'FA590');
      await expectCode(client, () => submitGroup(client, [first, loose], []), 'FA590');
      // Outra rede não vê; sem permissão de conferir não abre.
      await setUser(client, b.admin.id);
      await expectCode(client, () => group(client, ids), 'FA006');
      await setUser(client, buyer.id);
      await expectCode(client, () => group(client, ids), 'FA002');
      // O gerente abre o grupo pela permissão da conferência pela nota, mas não envia contagem.
      await setUser(client, manager.id);
      expect(await group(client, ids)).toMatchObject({ can_count: false, can_fill: true });
      await expectCode(client, () => submitGroup(client, ids, []), 'FA002');
      // Nota já conferida sai do grupo.
      await setUser(client, a.admin.id);
      await byInvoice(client, [third]);
      await expectCode(client, () => group(client, ids), 'FA630');
      expect(await group(client, [first, second])).toMatchObject({ can_count: true });
    });
  });

  it('a tela do grupo é cega e soma o mesmo produto numa linha; a comparação diz abaixo, confere ou passou', async () => {
    await asUser(a.admin.id, async (client) => {
      const { prodA, prodB, first, second, third, ids } = await threeInvoices(client);
      const screen = await group(client, ids);
      expect(screen.supplier_name).toBe('DISTRIBUIDORA DO LANCAMENTO LTDA');
      expect(screen.invoices.map((row) => row.id)).toEqual([first, second, third]);
      expect(screen.invoices[1]).toMatchObject({ item_count: 2, checkin_status: null });
      expect(screen.items).toHaveLength(2);
      const lineA = screen.items.find((row) => row.product_id === prodA.id);
      expect(lineA).toMatchObject({ fraction: 1, units: ['CX'], barcodes: [prodA.code] });
      expect(lineA.invoice_numbers).toHaveLength(3);
      expect(JSON.stringify(screen)).not.toMatch(/quantity|expected|invoice_stock/);
      expect(await compare(client, ids, prodA.id, 5)).toEqual({ status: 'under' });
      expect(await compare(client, ids, prodA.id, 6)).toEqual({ status: 'match' });
      expect(await compare(client, ids, prodA.id, 7)).toEqual({ status: 'over' });
      expect(await compare(client, ids, prodB.id, 4)).toEqual({ status: 'match' });
      await expectCode(client, () => compare(client, ids, prodA.id, -1), 'FA629');
      await expectCode(client, () => compare(client, ids, a.branch1.id, 1), 'FA629');
    });
  });

  it('a contagem do grupo é repartida na ordem do número; a falta fica na última nota do produto', async () => {
    await asUser(a.admin.id, async (client) => {
      const { prodA, prodB, first, second, third, ids } = await threeInvoices(client);
      const counts = (qa, qb) => [{ product_id: prodA.id, stock_quantity: qa }, { product_id: prodB.id, stock_quantity: qb }];
      await expectCode(client, () => submitGroup(client, ids, [{ product_id: prodA.id, stock_quantity: 6 }]), 'FA629');
      await expectCode(client, () => submitGroup(client, ids, counts(6, 'x')), 'FA629');
      await expectCode(client, () => submitGroup(client, ids, [...counts(6, 4), { product_id: a.branch1.id, stock_quantity: 1 }]), 'FA629');
      await expectCode(client, () => submitGroup(client, ids, null), 'FA629');
      // A: 6 nas notas, 5 contados -> falta 1 na terceira. B confere.
      const result = await submitGroup(client, ids, counts(5, 4));
      expect(result.group).not.toBeNull();
      expect(result.invoices).toEqual([
        { id: first, number: await numberOf(client, first), series: 1, status: 'done', divergent: 0 },
        { id: second, number: await numberOf(client, second), series: 1, status: 'done', divergent: 0 },
        { id: third, number: await numberOf(client, third), series: 1, status: 'divergent', divergent: 1 },
      ]);
      expect(await lastCounts(client, first)).toEqual([{ item_number: 1, counted: 2, expected: 2 }]);
      expect(await lastCounts(client, second)).toEqual([{ item_number: 1, counted: 3, expected: 3 }, { item_number: 2, counted: 4, expected: 4 }]);
      expect(await lastCounts(client, third)).toEqual([{ item_number: 1, counted: 0, expected: 1 }]);
      expect(await checkin(client, third)).toMatchObject({ status: 'divergent', grouped: true, by_invoice: false });
      const audit = (await client.query("SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'checkin_counted'", [first])).rows;
      expect(audit).toEqual([{ detail: { attempt: 1, status: 'done', divergent_items: 0, grouped: true } }]);
      const { rows: refs } = await client.query('SELECT DISTINCT group_ref FROM purchase_checkin WHERE invoice_id = ANY ($1)', [ids]);
      expect(refs).toEqual([{ group_ref: result.group }]);
      // A nota que ficou com a falta segue o fluxo de sempre: aceite da divergência.
      await client.query('SELECT app.accept_purchase_checkin($1, $2)', [third, 'Faltou 1 caixa na entrega do grupo']);
      expect((await checkin(client, third)).shortages).toHaveLength(1);
    });
  });

  it('falta maior que a última nota desce para a anterior; a sobra fica na última; o grupo também confere pela nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const short = await threeInvoices(client);
      const countsOf = (set, qa, qb) => [{ product_id: set.prodA.id, stock_quantity: qa }, { product_id: set.prodB.id, stock_quantity: qb }];
      // A: 6 nas notas, 3 contados -> a primeira recebe 2, a segunda 1 de 3 e a terceira nada. B passou em 2.
      const shortResult = await submitGroup(client, short.ids, countsOf(short, 3, 6));
      expect(shortResult.invoices.map((row) => [row.status, row.divergent])).toEqual([['done', 0], ['divergent', 2], ['divergent', 1]]);
      expect(await lastCounts(client, short.second)).toEqual([{ item_number: 1, counted: 1, expected: 3 }, { item_number: 2, counted: 6, expected: 4 }]);
      expect(await lastCounts(client, short.third)).toEqual([{ item_number: 1, counted: 0, expected: 1 }]);
      // Recontagem das duas que ficaram divergentes, agora batendo (A: 3 + 1).
      const again = await submitGroup(client, [short.second, short.third], countsOf(short, 4, 4));
      expect(again.invoices.map((row) => row.status)).toEqual(['done', 'done']);

      const over = await threeInvoices(client);
      const overResult = await submitGroup(client, over.ids, countsOf(over, 8, 4));
      expect(overResult.invoices.map((row) => row.status)).toEqual(['done', 'done', 'divergent']);
      expect(await lastCounts(client, over.third)).toEqual([{ item_number: 1, counted: 3, expected: 1 }]);

      const filled = await threeInvoices(client);
      await setUser(client, manager.id);
      const filledResult = await byInvoice(client, filled.ids);
      expect(filledResult.group).not.toBeNull();
      expect(filledResult.invoices.map((row) => row.status)).toEqual(['done', 'done', 'done']);
      expect(await checkin(client, filled.second)).toMatchObject({ status: 'done', by_invoice: true, grouped: true });
    });
  });
});

