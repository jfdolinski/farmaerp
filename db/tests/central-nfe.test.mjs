import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import {
  appPool, asOwner, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, postInvoice } from './helpers.mjs';

let a;
let b;
let manager;
let buyer;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const newUser = async (name) => (await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name],
  )).rows[0];
  manager = await newUser('Gerente lançamento');
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [manager.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  // O cancelar não vem no Gerente padrão: a rede dá no perfil (aqui, um perfil a mais do gerente).
  const { rows: [canceller] } = await ownerPool.query(
    `INSERT INTO role (economic_group_id, name) VALUES ($1, 'Cancela nota') RETURNING *`, [a.group.id],
  );
  await ownerPool.query(
    `INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('purchases.cancel', 'purchases.return')`, [canceller.id],
  );
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, canceller.id, a.branch1.id]);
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
// A filial emitente precisa dos dados fiscais completos (endereço, inscrição e regime).
beforeAll(async () => {
  await ownerPool.query(
    `UPDATE branch SET state = 'SP', state_registration = '110042490114', street = 'Rua das Flores', street_number = '100', district = 'Centro',
            city = 'São Paulo', city_code = '3550308', postal_code = '01001000'
      WHERE id = $1`,
    [a.branch1.id],
  );
  await ownerPool.query('UPDATE company SET tax_regime = 1 WHERE id = (SELECT company_id FROM branch WHERE id = $1)', [a.branch1.id]);
});
afterAll(closePools);

it('filial sem os dados fiscais completos não emite', async () => {
  const owner = await ownerPool.connect();
  try {
    await owner.query('BEGIN');
    await owner.query(`SELECT set_config('app.user_id', $1, true)`, [a.admin.id]);
    await owner.query('UPDATE branch SET street = NULL WHERE id = $1', [a.branch1.id]);
    const prod = await product(owner);
    const id = await invoiceFor(owner, prod, { quantity: '4', unitPrice: '10', productsValue: '40.00' });
    await post(owner, id);
    const [it] = await itemsOf(owner, id);
    const returnId = await devolve(owner, id, [{ itemId: it.id, quantity: 1 }]);
    await owner.query('SAVEPOINT s');
    await expect(owner.query('SELECT app.return_nfe_prepare($1)', [returnId])).rejects.toSatisfy(hasCode('FA724'));
    await owner.query('ROLLBACK TO s');
  } finally {
    await owner.query('ROLLBACK');
    owner.release();
  }
});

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
const devolve = (client, id, items, reason = 'Embalagem avariada') =>
  client.query('SELECT app.return_purchase_items($1, $2::jsonb, $3) AS id', [id, JSON.stringify(items), reason]).then((r) => r.rows[0].id);
const as = (client, user) => client.query(`SELECT set_config('app.user_id', $1, true)`, [user.id]);
const returnsOf = (client, id) => client.query('SELECT app.purchase_invoice_returns($1) AS x', [id]).then((r) => r.rows[0].x);
const audit = (client, id) => client.query('SELECT app.purchase_invoice_extra($1) AS x', [id]).then((r) => r.rows[0].x.audit);
const tracked = async (client, data = {}) => {
  const prod = await product(client, data);
  await client.query('SELECT app.set_batch_tracking($1, $2, true)', [prod.id, a.branch1.id]);
  return prod;
};
const batchId = (client, prod, number) =>
  client.query('SELECT id FROM v_product_batch WHERE product_id = $1 AND batch_number = $2', [prod.id, number]).then((r) => r.rows[0].id);
const balances = (client, productId) =>
  client.query(
    `SELECT pb.batch_number, sb.quantity FROM v_stock_balance sb JOIN v_product_batch pb ON pb.id = sb.batch_id
      WHERE sb.product_id = $1 ORDER BY pb.batch_number`, [productId],
  ).then((r) => r.rows);

const prepare = (client, returnId) => client.query('SELECT app.return_nfe_prepare($1) AS x', [returnId]).then((r) => r.rows[0].x);
const store = (client, prepared, overrides = {}) => client.query(
  'SELECT app.return_nfe_store($1, $2, $3, $4, $5, $6, $7, $8) AS id',
  [prepared.returnId, overrides.series ?? prepared.series, overrides.number ?? prepared.number,
    overrides.key ?? `3526111122233300018155${String(prepared.series).padStart(3, '0')}${String(prepared.number).padStart(9, '0')}1112233440`,
    2, '<NFe>' + 'x'.repeat(200) + '</NFe>', '2026-11-27T16:00:00Z', prepared.totalValue],
).then((r) => r.rows[0].id);
const result = (client, id, value) => client.query('SELECT app.central_nfe_result($1, $2::jsonb) AS s', [id, JSON.stringify(value)]).then((r) => r.rows[0].s);
const supplierAddress = {
  legalName: 'DISTRIBUIDORA DO LANCAMENTO LTDA', stateRegistration: '110.042.490.114', postalCode: '01310100', street: 'Avenida Paulista',
  streetNumber: '1000', district: 'Bela Vista', city: 'São Paulo', cityCode: '3550308', state: 'SP', email: 'fiscal@fornecedor.test',
};
async function returned(client, itemData = {}) {
  const prod = await product(client);
  const id = await invoiceFor(client, prod, { quantity: '4', unitPrice: '10', productsValue: '40.00', ...itemData });
  await post(client, id);
  const [it] = await itemsOf(client, id);
  const { rows: [inv] } = await client.query('SELECT supplier_id, access_key, number FROM purchase_invoice WHERE id = $1', [id]);
  const returnId = await devolve(client, id, [{ itemId: it.id, quantity: 2 }]);
  return { prod, invoiceId: id, item: it, supplierId: inv.supplier_id, accessKey: inv.access_key, invoiceNumber: inv.number, returnId };
}

describe('NF-e de devolução emitida pela central', () => {
  it('sem endereço completo do fornecedor, avisa; com ele, prepara o espelho da devolução', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client, { discount: '4.00', freight: '2.00', ipi: '1.20', st: '0.80' });
      await expectCode(client, () => prepare(client, r.returnId), 'FA771');
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      const prepared = await prepare(client, r.returnId);
      expect(prepared).toMatchObject({ returnId: r.returnId, number: 1, totalValue: 20, hasCertificate: false });
      // A série é a menor que nenhum caixa da filial usa no modelo 55.
      const { rows: used } = await client.query("SELECT series FROM terminal_fiscal_series WHERE branch_id = $1 AND model = '55'", [a.branch1.id]);
      expect(used.map((u) => u.series)).not.toContain(prepared.series);
      expect(prepared.series).toBe([1, 2, 3, 4, 5].find((n) => !used.map((u) => u.series).includes(n)));
      const { input } = prepared;
      expect(input).toMatchObject({
        operation: 'DEVOLUCAO DE COMPRA', purpose: 4, presence: 0, finalConsumer: false, series: prepared.series, number: 1, references: [r.accessKey],
      });
      expect(input.recipient).toMatchObject({
        cnpj: expect.stringMatching(/^\d{14}$/), name: 'DISTRIBUIDORA DO LANCAMENTO LTDA', ieIndicator: 1, stateRegistration: '110042490114',
        street: 'Avenida Paulista', number: '1000', cityCode: '3550308', uf: 'SP', postalCode: '01310100', email: 'fiscal@fornecedor.test',
      });
      expect(input.items).toHaveLength(1);
      // Metade do item: 2 de 4 CX (a nota é na unidade da nota de compra).
      expect(input.items[0]).toMatchObject({
        unit: 'CX', quantityMilli: 2000, unitPriceCents: 1000, grossCents: 2000, discountCents: 200, freightCents: 100,
        ipiReturnedCents: 60, otherCents: 40, returnPercent: 50, ncm: '30049099',
      });
      // Com ST na compra: CFOP 5411 e, no Simples, CSOSN 500 (padrões a confirmar com o contador).
      expect(input.items[0].tax).toMatchObject({ cfop: '5411', icms_csosn: '500', pis_cst: '49', cofins_cst: '49' });
      expect(input.additionalInfo).toContain(`Devolução 1 da NF-e ${r.invoiceNumber} série 1 de `);
      expect(input.additionalInfo).toContain('Motivo: Embalagem avariada');
    });
  });

  it('sem ST usa o CFOP 5202; a regra da filial vale (e muda o CFOP)', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      expect((await prepare(client, r.returnId)).input.items[0].tax.cfop).toBe('5202');
    });
  });

  it('a natureza da operação e a finalidade vêm do cadastro de operações; sem a operação, valem os padrões', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      const save = (id, data) => client.query('SELECT app.save_fiscal_operation($1, $2::jsonb)', [id, JSON.stringify(data)]);
      const op = (await client.query("SELECT id FROM v_fiscal_operation WHERE kind = 'purchase_return' AND direction = 'exit'")).rows[0];
      await save(op.id, { name: 'Devolução ao fornecedor', kind: 'purchase_return' });
      expect((await prepare(client, r.returnId)).input).toMatchObject({ operation: 'Devolução ao fornecedor', purpose: 4 });
      // O CFOP passa para uma operação de outro tipo: a nota de devolução não usa o nome dela.
      await save(op.id, { name: 'Devolução ao fornecedor', kind: 'other' });
      expect((await prepare(client, r.returnId)).input).toMatchObject({ operation: 'DEVOLUCAO DE COMPRA', purpose: 4 });
    });
  });

  it('numeração da central: série que nenhum caixa usa no modelo 55, um número por emissão', async () => {
    await asUser(a.admin.id, async (client) => {
      const first = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [first.supplierId, JSON.stringify(supplierAddress)]);
      const p1 = await prepare(client, first.returnId);
      const id = await store(client, p1);
      expect(await result(client, id, { kind: 'rejected', status_code: '539', reason: 'Duplicidade' })).toBe('rejected');
      // Recusada: pode emitir de novo, com outro número.
      const p2 = await prepare(client, first.returnId);
      expect(p2.number).toBe(p1.number + 1);
      expect(p2.series).toBe(p1.series);
      // Número que não é o reservado não entra.
      await expectCode(client, () => store(client, p2, { number: p2.number + 5 }), 'FA931');
    });
  });

  it('pendente segura a devolução; a resposta da Sefaz autoriza e a nota não muda mais', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      const prepared = await prepare(client, r.returnId);
      const id = await store(client, prepared);
      await expectCode(client, () => prepare(client, r.returnId), 'FA773');
      const { rows: pending } = await client.query('SELECT * FROM app.return_nfe_pending($1)', [r.returnId]);
      expect(pending).toEqual([expect.objectContaining({ id, environment: 2 })]);
      expect(await result(client, id, { kind: 'unavailable', reason: 'Sem resposta' })).toBe('pending');
      const procXml = '<nfeProc>' + 'y'.repeat(200) + '</nfeProc>';
      expect(await result(client, id, {
        kind: 'authorized', protocol: '135260000000777', authorized_at: '2026-11-27T16:00:05Z', xml: procXml, status_code: '100', reason: 'Autorizado o uso da NF-e',
      })).toBe('authorized');
      const { rows: [saved] } = await client.query('SELECT status, protocol, xml FROM central_nfe WHERE id = $1', [id]);
      expect(saved).toEqual({ status: 'authorized', protocol: '135260000000777', xml: procXml });
      // Já respondida: nada muda.
      expect(await result(client, id, { kind: 'rejected', status_code: '999', reason: 'x' })).toBe('authorized');
      await expectCode(client, () => prepare(client, r.returnId), 'FA773');
      const list = (await client.query('SELECT app.purchase_invoice_return_nfes($1) AS x', [r.invoiceId])).rows[0].x;
      expect(list).toEqual([expect.objectContaining({ id, return_id: r.returnId, status: 'authorized', protocol: '135260000000777', total_value: 20 })]);
      const { rows: [file] } = await client.query('SELECT * FROM app.central_nfe_xml($1)', [id]);
      expect(file).toMatchObject({ status: 'authorized', xml: procXml });
    });
  });

  it('contingência SVC: a pendente troca a chave e o XML uma vez só; a pendente diz a forma de emissão', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      const prepared = await prepare(client, r.returnId);
      const id = await store(client, prepared);
      expect((await client.query('SELECT emission_type FROM app.return_nfe_pending($1)', [r.returnId])).rows).toEqual([{ emission_type: 1 }]);
      const svcKey = `3526111122233300018155${String(prepared.series).padStart(3, '0')}${String(prepared.number).padStart(9, '0')}6112233440`;
      const svcXml = '<NFe>' + 'z'.repeat(200) + '</NFe>';
      const contingency = (key, xml, type, noteId = id) =>
        client.query('SELECT app.central_nfe_contingency($1, $2, $3, $4::smallint)', [noteId, key, xml, type]);
      // Outro grupo não acha a nota; quem não emite NF-e na filial não troca.
      const as = (user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
      await as(b.admin);
      await expectCode(client, () => contingency(svcKey, svcXml, 6), 'FA006');
      await as(buyer);
      await expectCode(client, () => contingency(svcKey, svcXml, 6), 'FA002');
      await as(a.admin);
      await contingency(svcKey, svcXml, 6);
      const { rows: [saved] } = await client.query('SELECT access_key, xml, emission_type, series, number::int AS number FROM central_nfe WHERE id = $1', [id]);
      expect(saved).toEqual({ access_key: svcKey, xml: svcXml, emission_type: 6, series: prepared.series, number: prepared.number });
      expect((await client.query('SELECT emission_type, access_key FROM app.return_nfe_pending($1)', [r.returnId])).rows)
        .toEqual([{ emission_type: 6, access_key: svcKey }]);
      // Já em SVC: não troca de novo, nem volta para a normal.
      await expectCode(client, () => contingency(svcKey.replace(/0$/, '1'), svcXml, 7), 'FA772');
      await expectCode(client, () => contingency(svcKey, svcXml, 1), 'FA772');
      await expectCode(client, () => contingency(svcKey, svcXml, 9), 'FA772');
      // Autorizada: não muda.
      await result(client, id, { kind: 'authorized', protocol: '135260000000778', authorized_at: '2026-11-27T16:00:05Z', xml: '<nfeProc>' + 'y'.repeat(200) + '</nfeProc>', status_code: '100', reason: 'Autorizado' });
      await expectCode(client, () => contingency(svcKey, svcXml, 7), 'FA772');
      // Nota normal já autorizada também não vai para a SVC.
      const other = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [other.supplierId, JSON.stringify(supplierAddress)]);
      const otherId = await store(client, await prepare(client, other.returnId));
      await result(client, otherId, { kind: 'authorized', protocol: '135260000000779', authorized_at: '2026-11-27T16:00:05Z', xml: '<nfeProc>' + 'w'.repeat(200) + '</nfeProc>', status_code: '100', reason: 'Autorizado' });
      await expectCode(client, () => contingency(svcKey.replace(/0$/, '9'), svcXml, 6, otherId), 'FA772');
      // Nem trocando só a chave (com o mesmo XML).
      await expectCode(client, () => contingency(svcKey.replace(/0$/, '9'), '<nfeProc>' + 'w'.repeat(200) + '</nfeProc>', 6, otherId), 'FA772');
    });
    await asUser(b.admin.id, async (client) => {
      await expectCode(client, () => client.query('SELECT app.central_nfe_contingency(gen_random_uuid(), $1, $2, 6::smallint)', ['1', '<x/>']), 'FA006');
    });
  });

  it('cancelamento: só a autorizada, até 24 horas, por quem emite; a devolução fica e aceita NF-e nova', async () => {
    const hoursAgo = (h) => new Date(Date.now() - h * 3_600_000).toISOString();
    const procXml = '<nfeProc>' + 'c'.repeat(200) + '</nfeProc>';
    const cancelEvent = {
      reason: 'Valores da devolução errados', protocol: '135260000000901', status_code: '135',
      xml: '<procEventoNFe>' + 'e'.repeat(200) + '</procEventoNFe>', registered_at: new Date().toISOString(),
    };
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      const prepared = await prepare(client, r.returnId);
      const id = await store(client, prepared);
      const context = (noteId) => client.query('SELECT * FROM app.central_nfe_cancel_context($1)', [noteId]).then((x) => x.rows);
      const register = (noteId) => client.query('SELECT app.central_nfe_cancel_register($1, $2::jsonb) AS s', [noteId, JSON.stringify(cancelEvent)])
        .then((x) => x.rows[0].s);
      const list = async () => (await client.query('SELECT app.purchase_invoice_return_nfes($1) AS x', [r.invoiceId])).rows[0].x;
      // Pendente não se cancela.
      await expectCode(client, () => context(id), 'FA787');
      await expectCode(client, () => register(id), 'FA787');
      const authorizedAt = hoursAgo(23);
      await result(client, id, { kind: 'authorized', protocol: '135260000000780', authorized_at: authorizedAt, xml: procXml, status_code: '100', reason: 'Autorizado' });
      expect((await context(id))[0]).toMatchObject({
        id, status: 'authorized', model: '55', emission_type: 1, protocol: '135260000000780', access_key: expect.stringMatching(/^\d{44}$/), state: 'SP',
      });
      expect(new Date((await list())[0].cancelable_until).getTime() - new Date(authorizedAt).getTime()).toBe(24 * 3_600_000);
      // Outro grupo não acha; quem não emite NF-e na filial não cancela.
      await as(client, b.admin);
      await expectCode(client, () => context(id), 'FA006');
      await expectCode(client, () => register(id), 'FA006');
      await as(client, buyer);
      await expectCode(client, () => context(id), 'FA002');
      await expectCode(client, () => register(id), 'FA002');
      await as(client, a.admin);
      const stockBefore = await stockOf(client, r.prod.id);
      expect(await register(id)).toBe('canceled');
      const { rows: [saved] } = await client.query(
        'SELECT status, protocol, xml, cancel_reason, cancel_protocol, canceled_by FROM central_nfe WHERE id = $1', [id],
      );
      expect(saved).toEqual({
        status: 'canceled', protocol: '135260000000780', xml: procXml, cancel_reason: 'Valores da devolução errados',
        cancel_protocol: '135260000000901', canceled_by: a.admin.id,
      });
      // Repetido: responde que está feito; o contexto volta como está.
      expect(await register(id)).toBe('canceled');
      expect((await context(id))[0]).toMatchObject({ status: 'canceled' });
      // A devolução e o estoque ficam; a lista mostra a cancelada sem prazo.
      expect(await stockOf(client, r.prod.id)).toBe(stockBefore);
      expect((await list())[0]).toMatchObject({ id, status: 'canceled', cancel_reason: 'Valores da devolução errados', cancelable_until: null });
      expect((await client.query('SELECT * FROM app.central_nfe_cancel_xml($1)', [id])).rows).toEqual([{ access_key: expect.any(String), xml: cancelEvent.xml }]);
      // A devolução aceita uma NF-e nova, com outro número.
      const again = await prepare(client, r.returnId);
      expect(again.number).toBe(prepared.number + 1);
      const second = await store(client, again);
      expect((await client.query('SELECT * FROM app.central_nfe_cancel_xml($1)', [second])).rows).toEqual([]);
      await expectCode(client, () => prepare(client, r.returnId), 'FA773');
      // Fora das 24 horas: FA786.
      const late = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [late.supplierId, JSON.stringify(supplierAddress)]);
      const lateId = await store(client, await prepare(client, late.returnId));
      await result(client, lateId, { kind: 'authorized', protocol: '135260000000781', authorized_at: hoursAgo(25), xml: procXml, status_code: '100', reason: 'Autorizado' });
      await expectCode(client, () => context(lateId), 'FA786');
      expect((await client.query('SELECT app.purchase_invoice_return_nfes($1) AS x', [late.invoiceId])).rows[0].x[0].cancelable_until).toBeNull();
    });
  });

  it('cancelada não volta e o cancelamento só se grava na passagem da autorizada', async () => {
    await asOwner(async (client) => {
      await as(client, a.admin);
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      const id = await store(client, await prepare(client, r.returnId));
      const update = (sql) => client.query(`UPDATE central_nfe SET ${sql} WHERE id = $1`, [id]);
      const cancelSql = `status = 'canceled', cancel_reason = 'Motivo com mais de quinze letras', cancel_protocol = '135260000000902',
        cancel_xml = repeat('e', 120), canceled_at = now(), canceled_by = '${a.admin.id}'`;
      // Pendente não vira cancelada, nem ganha dados de cancelamento.
      await expectCode(client, () => update(cancelSql + `, protocol = '135260000000782', authorized_at = now()`), 'FA772');
      await expectCode(client, () => update("cancel_reason = 'Motivo com mais de quinze letras'"), 'FA772');
      await update(`status = 'authorized', protocol = '135260000000782', authorized_at = now(), xml = repeat('p', 150)`);
      // Autorizada sem os dados do cancelamento não vira cancelada.
      await expectCode(client, () => update("status = 'canceled'"), 'FA931');
      // Nem com outro XML.
      await expectCode(client, () => update(cancelSql + ", xml = repeat('q', 150)"), 'FA772');
      await update(cancelSql);
      // Cancelada não volta nem muda o cancelamento.
      await expectCode(client, () => update("status = 'authorized'"), 'FA772');
      await expectCode(client, () => update("cancel_reason = 'Outro motivo com mais de quinze'"), 'FA772');
      await expectCode(client, () => update("xml = repeat('r', 150)"), 'FA772');
    });
  });

  it('só quem tem a permissão de emitir; outro grupo não enxerga', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      await as(client, manager);
      await expectCode(client, () => prepare(client, r.returnId), 'FA002');
      await as(client, b.admin);
      await expectCode(client, () => prepare(client, r.returnId), 'FA006');
    });
    const { rows } = await ownerPool.query(
      `SELECT r.name FROM role_permission rp JOIN role r ON r.id = rp.role_id JOIN permission p ON p.id = rp.permission_id
        WHERE p.code = 'fiscal.nfe_issue' AND r.economic_group_id = $1 AND r.system_key IS NULL AND rp.deleted_at IS NULL`,
      [a.group.id],
    );
    expect(rows).toEqual([]);
  });

  it('fora do estado usa o CFOP 6xxx; regime normal leva a alíquota do ICMS da compra', async () => {
    const owner = await ownerPool.connect();
    try {
      await owner.query('BEGIN');
      await owner.query(`SELECT set_config('app.user_id', $1, true)`, [a.admin.id]);
      await owner.query(`UPDATE branch SET state = 'SP' WHERE id = $1`, [a.branch1.id]);
      const company = (await owner.query('SELECT company_id FROM branch WHERE id = $1', [a.branch1.id])).rows[0].company_id;
      await owner.query('UPDATE company SET tax_regime = 3 WHERE id = $1', [company]);
      const r = await returned(owner);
      await owner.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify({ ...supplierAddress, state: 'PR', stateRegistration: null })]);
      await owner.query(
        `UPDATE purchase_invoice SET content = $2::jsonb, content_read_at = now() WHERE id = $1`,
        [r.invoiceId, JSON.stringify({ det: [{ '@_nItem': '1', imposto: { ICMS: { ICMS00: { orig: '2', CST: '00', pICMS: '12.00' } } } }] })],
      );
      const prepared = await prepare(owner, r.returnId);
      expect(prepared.input.recipient).toMatchObject({ uf: 'PR', ieIndicator: 9 });
      expect(prepared.input.items[0].tax).toMatchObject({ cfop: '6202', icms_cst: '00', icms_rate: 12, origin: 2 });
    } finally {
      await owner.query('ROLLBACK');
      owner.release();
    }
  });
});

describe('carta de correção da NF-e da central (CC-e)', () => {
  let stockOnly;
  beforeAll(async () => {
    const { rows: [role] } = await ownerPool.query(`INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só estoque CC-e') RETURNING *`, [a.group.id]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'stock.view'", [role.id]);
    stockOnly = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Só estoque'])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [stockOnly.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [stockOnly.id, role.id, a.branch1.id]);
  });
  const TEXT = 'Endereço de entrega: Rua das Acácias, 200';
  const event = (sequence, protocol, correction = TEXT) => ({
    sequence, correction, protocol, status_code: '135', xml: '<procEventoNFe>' + 'k'.repeat(200) + '</procEventoNFe>',
    registered_at: new Date().toISOString(),
  });
  const nfeXml = '<nfeProc>' + 'n'.repeat(200) + '</nfeProc>';
  async function authorizedNote(client, protocol) {
    const r = await returned(client);
    await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
    const id = await store(client, await prepare(client, r.returnId));
    return { id, authorize: () => result(client, id, { kind: 'authorized', protocol, authorized_at: new Date().toISOString(), xml: nfeXml, status_code: '100', reason: 'Autorizado' }) };
  }
  const calls = (client, id) => ({
    context: (text = TEXT) => client.query("SELECT * FROM app.nfe_correction_context('central', $1, $2)", [id, text]).then((x) => x.rows),
    register: (value) => client.query("SELECT app.nfe_correction_register('central', $1, $2::jsonb) AS id", [id, JSON.stringify(value)]).then((x) => x.rows[0].id),
    screen: () => client.query("SELECT app.nfe_corrections('central', $1) AS x", [id]).then((x) => x.rows[0].x),
    file: (correctionId) => client.query('SELECT * FROM app.nfe_correction_file($1)', [correctionId]).then((x) => x.rows),
  });

  it('só a autorizada, com o texto que a Sefaz aceita; a sequência anda, o repetido devolve a mesma e o limite é 20', async () => {
    await asUser(a.admin.id, async (client) => {
      const note = await authorizedNote(client, '135260000000990');
      const { context, register, screen, file } = calls(client, note.id);
      // Pendente: não manda carta (nem registra), mas a tela abre.
      await expectCode(client, () => context(), 'FA787');
      await expectCode(client, () => register(event(1, '135260000000989')), 'FA787');
      expect(await screen()).toMatchObject({ status: 'pending', can_send: false, count: 0, corrections: [], note_kind: 'supplier_return' });
      await note.authorize();
      expect(await context()).toEqual([expect.objectContaining({ id: note.id, model: '55', sequence: 1, emission_type: 1, status: 'authorized' })]);
      // Texto: de 15 a 1000, numa linha, sem espaço nas pontas, sem símbolo fora do leiaute.
      await expectCode(client, () => context('Curto demais.'), 'FA790');
      await expectCode(client, () => context('x'.repeat(1001)), 'FA790');
      await expectCode(client, () => context('Primeira linha\nsegunda linha'), 'FA790');
      await expectCode(client, () => context(' Começa com espaço na frente'), 'FA790');
      await expectCode(client, () => context('Com emoji no meio 😀 do texto'), 'FA790');
      await expectCode(client, () => context(null), 'FA790');
      expect(await context('x'.repeat(1000))).toHaveLength(1);
      expect(await context('Ação: troca do CFOP é proibida; Ç ã ü º ª')).toHaveLength(1);

      const first = await register(event(1, '135260000000991'));
      // Pedido repetido (a mesma resposta da Sefaz): a mesma carta.
      expect(await register(event(1, '135260000000991'))).toBe(first);
      // A mesma sequência com outro protocolo: outra carta foi junto.
      await expectCode(client, () => register(event(1, '135260000000992', 'Outro texto com mais de quinze')), 'FA791');
      expect((await context())[0].sequence).toBe(2);
      // O que não é registro da Sefaz não grava.
      await expectCode(client, () => register(event(2, '135260000000993', 'Linha\nquebrada com mais de quinze')), 'FA790');
      await expectCode(client, () => register({ ...event(2, '135260000000993'), status_code: '573' }), 'FA792');
      await expectCode(client, () => register({ ...event(2, '13526') }), 'FA792');
      expect(await screen()).toMatchObject({
        count: 1, can_send: true, status: 'authorized', access_key: expect.any(String),
        corrections: [{ id: first, sequence: 1, correction: TEXT, protocol: '135260000000991', status_code: '135', requested_by: a.admin.name }],
      });
      expect(await file(first)).toEqual([{ access_key: expect.any(String), sequence: 1, xml: expect.stringContaining('procEventoNFe'), nfe_xml: nfeXml }]);
      // Quem vê a devolução e não emite NF-e: a tela diz que não pode mandar.
      await as(client, manager);
      expect(await screen()).toMatchObject({ count: 1, can_send: false });
      // Quem só vê o estoque não vê a nota da devolução (a da transferência, sim).
      await as(client, stockOnly);
      await expectCode(client, () => screen(), 'FA006');
      await as(client, a.admin);

      // 136 (registrada, ainda não vinculada) também vale; até 20 cartas, a última primeiro.
      await register({ ...event(2, '135260000001002'), status_code: '136' });
      for (let s = 3; s <= 20; s += 1) await register(event(s, String(135260000001000 + s)));
      await expectCode(client, () => context(), 'FA789');
      const full = await screen();
      expect(full).toMatchObject({ count: 20, can_send: false });
      expect(full.corrections.map((c) => c.sequence)).toEqual(Array.from({ length: 20 }, (_, i) => 20 - i));
      await expectCode(client, () => register(event(21, '135260000001021')), 'FA792');

      // Quem vê a devolução e não emite NF-e: vê as cartas, não manda.
      await as(client, manager);
      await expectCode(client, () => context(), 'FA002');
      await expectCode(client, () => register(event(21, '135260000001021')), 'FA002');
      expect(await screen()).toMatchObject({ count: 20, can_send: false });
      // Outro grupo não acha nada.
      await as(client, b.admin);
      await expectCode(client, () => screen(), 'FA006');
      await expectCode(client, () => context(), 'FA006');
      await expectCode(client, () => file(first), 'FA006');
      await expectCode(client, () => client.query("SELECT app.nfe_corrections('outra', $1)", [note.id]), 'FA005');
    });
  });

  it('cancelada: não manda carta nova, mas a que a Sefaz registrou no caminho fica registrada', async () => {
    await asUser(a.admin.id, async (client) => {
      const note = await authorizedNote(client, '135260000000994');
      await note.authorize();
      const { context, register, screen } = calls(client, note.id);
      expect((await context())[0].sequence).toBe(1);
      await client.query('SELECT app.central_nfe_cancel_register($1, $2::jsonb)', [note.id, JSON.stringify({
        reason: 'Valores da devolução errados', protocol: '135260000000995', status_code: '135',
        xml: '<procEventoNFe>' + 'e'.repeat(200) + '</procEventoNFe>', registered_at: new Date().toISOString(),
      })]);
      await expectCode(client, () => context(), 'FA787');
      const id = await register(event(1, '135260000000996'));
      expect(await screen()).toMatchObject({ status: 'canceled', can_send: false, count: 1, corrections: [{ id }] });
    });
  });

  it('registrada, a carta não muda', async () => {
    await asOwner(async (client) => {
      await as(client, a.admin);
      const note = await authorizedNote(client, '135260000000997');
      await note.authorize();
      const id = await calls(client, note.id).register(event(1, '135260000000998'));
      for (const sql of ["correction = 'Outro texto com mais de quinze'", "protocol = '135260000000999'", 'sequence = 2', "status_code = '136'", "xml = repeat('z', 150)"]) {
        await client.query('SAVEPOINT s');
        await expect(client.query(`UPDATE nfe_correction SET ${sql} WHERE id = $1`, [id])).rejects.toThrow();
        await client.query('ROLLBACK TO s');
      }
    });
  });
});

describe('carta de correção do fornecedor (nota de entrada)', () => {
  let viewer;
  beforeAll(async () => {
    const { rows: [role] } = await ownerPool.query(`INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só vê compras CC-e') RETURNING *`, [a.group.id]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'purchases.view'", [role.id]);
    viewer = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Vê compras'])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [viewer.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [viewer.id, role.id, a.branch1.id]);
  });
  const catalogWithMs = async (ms) => (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [
    JSON.stringify({ sourceKey: `cce-${randomBytes(4).toString('hex')}`, name: 'Com MS', msRegistration: ms }),
  ])).rows[0].id;
  const correctionOf = (client, invoiceId) => client.query('SELECT app.purchase_correction($1) AS x', [invoiceId]).then((r) => r.rows[0].x);

  it('lote digitado diferente do XML e MS diferente do Catálogo viram pendência ao lançar, com o texto do pedido', async () => {
    const catalogId = await catalogWithMs('1000000000009');
    await asUser(a.admin.id, async (client) => {
      const prod = await tracked(client, { catalogProductId: catalogId });
      const id = await invoiceFor(client, prod, {
        quantity: '2', productsValue: '21.00', anvisaCode: '1000000000008', description: 'DIPIRONA 500MG',
        batches: [{ number: 'A1', quantity: '2', expiresOn: '2028-01-31' }],
      });
      const [it] = await itemsOf(client, id);
      // Antes de lançar, nada.
      expect(await correctionOf(client, id)).toBeNull();
      await setBatches(client, it.id, [{ number: 'B2', quantity: '2', expiresOn: '2028-06-30' }]);
      await post(client, id);
      const correction = await correctionOf(client, id);
      expect(correction).toMatchObject({
        status: 'open', overdue: false, reminder_days: 7, can_manage: true, correction_by_email: false,
        lines: [
          { item_number: 1, field: 'batch', invoice_value: 'lote A1, validade 31/01/2028 (2)', correct_value: 'lote B2, validade 30/06/2028 (2)' },
          { item_number: 1, field: 'ms', invoice_value: '1000000000008', correct_value: '1000000000009' },
        ],
      });
      const { rows: [inv] } = await client.query('SELECT number, access_key FROM purchase_invoice WHERE id = $1', [id]);
      expect(correction.text).toContain(`NF-e nº ${inv.number}, série 1`);
      expect(correction.text).toContain(inv.access_key);
      expect(correction.text).toContain('- Item 1 (DIPIRONA 500MG): lote e validade informado na nota "lote A1, validade 31/01/2028 (2)"; o correto é "lote B2, validade 30/06/2028 (2)".');
      expect(correction.text).toContain('registro no Ministério da Saúde informado na nota "1000000000008"; o correto é "1000000000009"');

      // XML sem lote e a loja digitou: "sem lote".
      const prod2 = await tracked(client);
      const id2 = await invoiceFor(client, prod2, { quantity: '1', productsValue: '10.50', unitPrice: '10.5' }, { totals: { products: '10.50', invoice: '10.50' } });
      const [it2] = await itemsOf(client, id2);
      await setBatches(client, it2.id, [{ number: 'C3', quantity: '1', expiresOn: '2029-01-01' }]);
      await post(client, id2);
      expect((await correctionOf(client, id2)).lines).toEqual([
        expect.objectContaining({ field: 'batch', invoice_value: 'sem lote', correct_value: 'lote C3, validade 01/01/2029 (1)' }),
      ]);

      // Lote do XML aceito como veio e MS igual: sem pendência.
      const same = await tracked(client, { catalogProductId: await catalogWithMs('1000000000007') });
      const id3 = await invoiceFor(client, same, { anvisaCode: '1000000000007', batches: [{ number: 'D4', quantity: '2', expiresOn: '2028-01-31' }] });
      await post(client, id3);
      expect(await correctionOf(client, id3)).toBeNull();
      // Lotes digitados iguais aos do XML: também não.
      const id4 = await invoiceFor(client, same, { anvisaCode: '1000000000007', batches: [{ number: 'E5', quantity: '2', expiresOn: '2028-01-31' }] });
      const [it4] = await itemsOf(client, id4);
      await setBatches(client, it4.id, [{ number: 'E5', quantity: '2', expiresOn: '2028-01-31' }]);
      await post(client, id4);
      expect(await correctionOf(client, id4)).toBeNull();
    });
  });

  it('pedida, atrasada pelo prazo da rede e dispensada; só quem gerencia compras muda; outro grupo não vê', async () => {
    // Outra pendência, gravada antes e não atrasada: a atrasada vem antes dela na lista.
    const owner = await ownerPool.connect();
    try {
      await owner.query('BEGIN');
      await as(owner, a.admin);
      const prod = await tracked(owner);
      const older = await invoiceFor(owner, prod, { batches: [{ number: 'A0', quantity: '2', expiresOn: '2028-01-31' }] });
      await setBatches(owner, (await itemsOf(owner, older))[0].id, [{ number: 'Z0', quantity: '2', expiresOn: '2028-01-31' }]);
      await post(owner, older);
      await owner.query('COMMIT');
    } finally {
      owner.release();
    }
    await asOwner(async (client) => {
      await as(client, a.admin);
      const prod = await tracked(client);
      const id = await invoiceFor(client, prod, { batches: [{ number: 'A1', quantity: '2', expiresOn: '2028-01-31' }] });
      const [it] = await itemsOf(client, id);
      await setBatches(client, it.id, [{ number: 'Z9', quantity: '2', expiresOn: '2028-01-31' }]);
      await post(client, id);
      // Quem só vê compras: vê, não pede.
      await as(client, viewer);
      expect(await correctionOf(client, id)).toMatchObject({ status: 'open', can_manage: false });
      await expectCode(client, () => client.query('SELECT app.request_purchase_correction($1)', [id]), 'FA002');
      await expectCode(client, () => client.query('SELECT app.set_purchase_correction_days(3)'), 'FA002');
      // Outro grupo: não acha.
      await as(client, b.admin);
      expect(await correctionOf(client, id)).toBeNull();
      await expectCode(client, () => client.query('SELECT app.request_purchase_correction($1)', [id]), 'FA006');

      await as(client, a.admin);
      await client.query('SELECT app.request_purchase_correction($1)', [id]);
      await expectCode(client, () => client.query('SELECT app.request_purchase_correction($1)', [id]), 'FA818');
      expect(await correctionOf(client, id)).toMatchObject({ status: 'requested', request_channel: 'manual', requested_by: a.admin.name, overdue: false });
      // Prazo da rede de 2 dias e o pedido feito há 3: atrasada, e aparece primeiro na lista.
      await expectCode(client, () => client.query('SELECT app.set_purchase_correction_days(0)'), 'FA619');
      await client.query('SELECT app.set_purchase_correction_days(2)');
      expect((await client.query('SELECT app.purchase_correction_setting() AS x')).rows[0].x).toEqual({ reminder_days: 2, can_edit: true });
      await client.query("UPDATE purchase_correction SET requested_at = now() - interval '3 days' WHERE invoice_id = $1", [id]);
      expect(await correctionOf(client, id)).toMatchObject({ overdue: true, reminder_days: 2 });
      const list = (await client.query('SELECT app.purchase_corrections(false) AS x')).rows[0].x;
      expect(list[0]).toMatchObject({ invoice_id: id, overdue: true, status: 'requested', lines: 1 });
      // Dispensar pede o motivo; dispensada sai da lista das abertas e não volta.
      await expectCode(client, () => client.query("SELECT app.dismiss_purchase_correction($1, 'curto')".replace('curto', 'ab'), [id]), 'FA619');
      await client.query("SELECT app.dismiss_purchase_correction($1, 'Contador disse que não precisa')", [id]);
      expect(await correctionOf(client, id)).toMatchObject({ status: 'dismissed', dismiss_reason: 'Contador disse que não precisa', overdue: false });
      await expectCode(client, () => client.query("SELECT app.dismiss_purchase_correction($1, 'De novo, dispensar')", [id]), 'FA818');
      await expectCode(client, () => client.query("UPDATE purchase_correction SET status = 'open', dismissed_at = NULL, dismiss_reason = NULL WHERE invoice_id = $1", [id]), 'FA818');
      expect((await client.query('SELECT app.purchase_corrections(false) AS x')).rows[0].x.map((row) => row.invoice_id)).not.toContain(id);
      expect((await client.query('SELECT app.purchase_corrections(true) AS x')).rows[0].x.map((row) => row.invoice_id)).toContain(id);
    });
  });

  it('o fornecedor guarda a opção de pedir a carta por e-mail; a alteração sem o campo não mexe nela', async () => {
    await asUser(a.admin.id, async (client) => {
      const r = await returned(client);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify({ ...supplierAddress, correctionByEmail: true })]);
      const flag = async () => (await client.query('SELECT correction_by_email FROM v_supplier WHERE id = $1', [r.supplierId])).rows[0].correction_by_email;
      expect(await flag()).toBe(true);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify(supplierAddress)]);
      expect(await flag()).toBe(true);
      await client.query('SELECT app.update_supplier($1, $2::jsonb)', [r.supplierId, JSON.stringify({ ...supplierAddress, correctionByEmail: false })]);
      expect(await flag()).toBe(false);
    });
  });
});

describe('pedido de carta de correção por e-mail', () => {
  const asMail = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'mail', true)");
  const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [user.id]);
  /** Nota lançada com lote corrigido, de um fornecedor com ou sem a opção do e-mail. */
  async function postedWithCorrection(client, { byEmail = true, email = 'compras@fornecedor.test' } = {}) {
    const prod = await tracked(client);
    const id = await invoiceFor(client, prod, { batches: [{ number: 'A1', quantity: '2', expiresOn: '2028-01-31' }] });
    const { rows: [inv] } = await client.query('SELECT supplier_id FROM purchase_invoice WHERE id = $1', [id]);
    await client.query('SELECT app.update_supplier($1, $2::jsonb)', [inv.supplier_id, JSON.stringify({ ...supplierAddress, email, correctionByEmail: byEmail })]);
    const [it] = await itemsOf(client, id);
    await setBatches(client, it.id, [{ number: 'B2', quantity: '2', expiresOn: '2028-06-30' }]);
    await post(client, id);
    return id;
  }
  /** Conta de e-mail da filial da nota, com o envio dos pedidos ligado ou não. */
  async function branchMail(client, invoiceId, sendCorrections = true) {
    const { rows: [inv] } = await client.query('SELECT branch_id, economic_group_id FROM purchase_invoice WHERE id = $1', [invoiceId]);
    await client.query(
      `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                        encrypted_password, password_set_at, send_corrections)
       VALUES ($1, $2, 'loja@farmacia.test', 'smtp.farmacia.test', 587, 'imap.farmacia.test', 993, $3, now(), $4)
       ON CONFLICT (branch_id) WHERE deleted_at IS NULL DO UPDATE SET send_corrections = EXCLUDED.send_corrections`,
      [inv.economic_group_id, inv.branch_id, Buffer.alloc(40, 3), sendCorrections],
    );
    return inv.branch_id;
  }
  const emailOf = (client, invoiceId) => client.query(
    'SELECT e.* FROM purchase_correction_email e JOIN purchase_correction c ON c.id = e.correction_id WHERE c.invoice_id = $1', [invoiceId],
  ).then((r) => r.rows[0]);

  it('fornecedor com a opção: entra na fila, a rotina envia e a pendência fica pedida por e-mail', async () => {
    await asOwner(async (client) => {
      await as(client, a.admin);
      const id = await postedWithCorrection(client);
      expect(await emailOf(client, id)).toMatchObject({ to_address: 'compras@fornecedor.test', status: 'pending', attempts: 0 });
      expect((await client.query('SELECT app.purchase_correction($1) AS x', [id])).rows[0].x).toMatchObject({
        status: 'open', email: { to: 'compras@fornecedor.test', status: 'pending', attempts: 0 },
      });
      // Fora da rotina, nada.
      await expectCode(client, () => client.query('SELECT * FROM app.correction_email_claim(10)'), 'FA002');
      // Filial sem conta de e-mail, ou com o envio desligado: o pedido espera na fila.
      const queued = await emailOf(client, id);
      const claimedIds = async () => (await client.query('SELECT * FROM app.correction_email_claim(100)')).rows.map((row) => row.id);
      await asMail(client);
      expect(await claimedIds()).not.toContain(queued.id);
      await asPerson(client, a.admin);
      expect((await client.query('SELECT app.purchase_invoice_mail_enabled($1) AS x', [id])).rows[0].x).toBe(false);
      const branchId = await branchMail(client, id, false);
      expect((await client.query('SELECT app.purchase_invoice_mail_enabled($1) AS x', [id])).rows[0].x).toBe(false);
      await asMail(client);
      expect(await claimedIds()).not.toContain(queued.id);
      await asPerson(client, a.admin);
      await branchMail(client, id, true);
      expect((await client.query('SELECT app.purchase_invoice_mail_enabled($1) AS x', [id])).rows[0].x).toBe(true);
      // Outro grupo não sabe da nota.
      await asPerson(client, b.admin);
      expect((await client.query('SELECT app.purchase_invoice_mail_enabled($1) AS x', [id])).rows[0].x).toBe(false);
      await asMail(client);
      const claimed = (await client.query('SELECT * FROM app.correction_email_claim(100)')).rows;
      const mine = claimed.find((row) => row.id === queued.id);
      // A conta da filial vem junto, com a senha cifrada.
      expect(mine).toMatchObject({ branch_id: branchId, to_address: 'compras@fornecedor.test', from_address: 'loja@farmacia.test', smtp_host: 'smtp.farmacia.test', smtp_port: 587 });
      expect(Buffer.compare(mine.encrypted_password, Buffer.alloc(40, 3))).toBe(0);
      expect(mine.body).toContain('lote B2');
      expect(mine.subject).toMatch(/^Pedido de carta de correção - NF-e \d+ série 1$/);
      expect(mine.body).toContain('Solicitamos a emissão de carta de correção eletrônica (CC-e)');
      // Pego, não volta na próxima rodada antes da hora.
      expect((await client.query('SELECT * FROM app.correction_email_claim(100)')).rows.map((row) => row.id)).not.toContain(mine.id);
      expect((await client.query('SELECT app.correction_email_result($1, true, NULL) AS s', [mine.id])).rows[0].s).toBe('sent');
      expect((await client.query('SELECT app.correction_email_result($1, false, $2) AS s', [mine.id, 'x'])).rows[0].s).toBe('sent');
      await asPerson(client, a.admin);
      expect((await client.query('SELECT app.purchase_correction($1) AS x', [id])).rows[0].x).toMatchObject({
        status: 'requested', request_channel: 'email', requested_by: null, email: { status: 'sent', attempts: 1 },
      });
    });
  });

  it('senha recusada: a conta para, o pedido não perde a tentativa e sai quando a senha é trocada', async () => {
    await asOwner(async (client) => {
      await as(client, a.admin);
      const id = await postedWithCorrection(client);
      const email = await emailOf(client, id);
      const branchId = await branchMail(client, id);
      const claimedIds = async () => (await client.query('SELECT * FROM app.correction_email_claim(100)')).rows.map((row) => row.id);
      await asMail(client);
      expect(await claimedIds()).toContain(email.id);
      expect((await emailOf(client, id)).attempts).toBe(1);
      await client.query('SELECT app.mail_auth_failed($1, $2)', [branchId, email.id]);
      expect(await emailOf(client, id)).toMatchObject({
        status: 'pending', attempts: 0, last_error: 'O servidor de e-mail da filial recusou o usuário ou a senha',
      });
      // Já na hora de tentar de novo, mas a conta parada não envia.
      expect((await emailOf(client, id)).next_attempt_at.getTime()).toBeLessThanOrEqual(Date.now() + 1000);
      expect(await claimedIds()).not.toContain(email.id);
      // Passadas 6 horas, tenta de novo.
      await client.query("UPDATE branch_mail_account SET auth_failed_at = now() - interval '7 hours' WHERE branch_id = $1 AND deleted_at IS NULL", [branchId]);
      expect(await claimedIds()).toContain(email.id);
      // Senha nova solta na hora.
      await client.query('SELECT app.mail_auth_failed($1, $2)', [branchId, email.id]);
      await client.query('UPDATE purchase_correction_email SET next_attempt_at = now() WHERE id = $1', [email.id]);
      expect(await claimedIds()).not.toContain(email.id);
      await client.query('UPDATE branch_mail_account SET encrypted_password = $2 WHERE branch_id = $1 AND deleted_at IS NULL', [branchId, Buffer.alloc(40, 9)]);
      expect(await claimedIds()).toContain(email.id);
      // Pedido já enviado não ganha tentativa de volta.
      await client.query('SELECT app.correction_email_result($1, true, NULL)', [email.id]);
      await client.query('SELECT app.mail_auth_failed($1, $2)', [branchId, email.id]);
      expect(await emailOf(client, id)).toMatchObject({ status: 'sent', attempts: 1 });
    });
  });

  it('falha tenta de novo e, depois de 10 tentativas, fica para o pedido manual; pedido manual antes tira da fila', async () => {
    await asOwner(async (client) => {
      await as(client, a.admin);
      const id = await postedWithCorrection(client);
      const email = await emailOf(client, id);
      await branchMail(client, id);
      await asMail(client);
      await client.query('SELECT * FROM app.correction_email_claim(100)');
      expect((await client.query('SELECT app.correction_email_result($1, false, $2) AS s', [email.id, 'Servidor recusou'])).rows[0].s).toBe('pending');
      expect(await emailOf(client, id)).toMatchObject({ status: 'pending', last_error: 'Servidor recusou' });
      await client.query('UPDATE purchase_correction_email SET attempts = 10 WHERE id = $1', [email.id]);
      expect((await client.query('SELECT app.correction_email_result($1, false, $2) AS s', [email.id, 'De novo'])).rows[0].s).toBe('failed');
      await asPerson(client, a.admin);
      expect((await client.query('SELECT app.purchase_correction($1) AS x', [id])).rows[0].x).toMatchObject({ status: 'open', email: { status: 'failed' } });

      // Outra: pedida à mão antes do envio, o e-mail não sai.
      const manual = await postedWithCorrection(client);
      await client.query('SELECT app.request_purchase_correction($1)', [manual]);
      expect(await emailOf(client, manual)).toMatchObject({ status: 'skipped' });
      await asMail(client);
      const queued = await emailOf(client, manual);
      expect((await client.query('SELECT * FROM app.correction_email_claim(100)')).rows.map((row) => row.id)).not.toContain(queued.id);
      await asPerson(client, a.admin);
      // Sem a opção ou sem e-mail: sem fila.
      expect(await emailOf(client, await postedWithCorrection(client, { byEmail: false }))).toBeUndefined();
      expect(await emailOf(client, await postedWithCorrection(client, { email: null }))).toBeUndefined();
    });
  });
});

describe('carta de correção recebida do fornecedor (distribuição da Sefaz)', () => {
  it('o resumo marca a pendência como recebida; o evento completo traz o texto; o resumo repetido não apaga', async () => {
    await asOwner(async (client) => {
      await as(client, a.admin);
      const prod = await tracked(client);
      const id = await invoiceFor(client, prod, { batches: [{ number: 'A1', quantity: '2', expiresOn: '2028-01-31' }] });
      const [it] = await itemsOf(client, id);
      await setBatches(client, it.id, [{ number: 'B2', quantity: '2', expiresOn: '2028-06-30' }]);
      await post(client, id);
      await client.query('SELECT app.request_purchase_correction($1)', [id]);
      const { rows: [inv] } = await client.query('SELECT access_key FROM purchase_invoice WHERE id = $1', [id]);
      const record = (data, xml) => client.query('SELECT app.dfe_record_correction($1, $2::jsonb, $3)', [a.branch1.id, JSON.stringify(data), xml]);
      const summary = { accessKey: inv.access_key, sequence: 1, protocol: '135260000000555', registeredAt: '2026-11-28T10:00:00-03:00' };
      const summaryXml = '<resEvento>' + 'r'.repeat(60) + '</resEvento>';
      // Fora da rotina do download, nada.
      await expectCode(client, () => record(summary, summaryXml), 'FA002');
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
      await record(summary, summaryXml);
      await expectCode(client, () => record({ ...summary, sequence: 21 }, summaryXml), 'FA931');
      await as(client, a.admin);
      expect((await client.query('SELECT app.purchase_correction($1) AS x', [id])).rows[0].x).toMatchObject({
        status: 'received', received_at: expect.any(String),
        letters: [{ sequence: 1, protocol: '135260000000555', correction: null }],
      });
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
      const fullXml = '<procEventoNFe>' + 'f'.repeat(60) + '</procEventoNFe>';
      await record({ ...summary, text: 'Lote correto do item 1: B2, validade 30/06/2028' }, fullXml);
      await record(summary, summaryXml);
      // Outra carta (sequência 2) de uma nota sem pendência: fica guardada, sem erro.
      await record({ ...summary, accessKey: accessKey(cnpj(), 99), sequence: 2 }, summaryXml);
      await as(client, a.admin);
      const letters = (await client.query('SELECT app.purchase_correction($1) AS x', [id])).rows[0].x.letters;
      expect(letters).toEqual([{ sequence: 1, protocol: '135260000000555', registered_at: expect.any(String), correction: 'Lote correto do item 1: B2, validade 30/06/2028' }]);
      expect((await client.query('SELECT xml FROM supplier_correction WHERE access_key = $1', [inv.access_key])).rows[0].xml).toBe(fullXml);
      // Recebida não volta para pedida nem dispensa.
      await expectCode(client, () => client.query("SELECT app.dismiss_purchase_correction($1, 'Não precisa mais')", [id]), 'FA818');
      // Dispensada continua dispensada quando a carta chega depois (e a carta fica guardada).
      const other = await invoiceFor(client, prod, { batches: [{ number: 'C1', quantity: '2', expiresOn: '2028-01-31' }] });
      await setBatches(client, (await itemsOf(client, other))[0].id, [{ number: 'D2', quantity: '2', expiresOn: '2028-01-31' }]);
      await post(client, other);
      await client.query("SELECT app.dismiss_purchase_correction($1, 'Contador dispensou')", [other]);
      const { rows: [otherInv] } = await client.query('SELECT access_key FROM purchase_invoice WHERE id = $1', [other]);
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
      await record({ ...summary, accessKey: otherInv.access_key }, summaryXml);
      await as(client, a.admin);
      expect((await client.query('SELECT app.purchase_correction($1) AS x', [other])).rows[0].x).toMatchObject({ status: 'dismissed', letters: [{ sequence: 1 }] });
    });
  });
});
