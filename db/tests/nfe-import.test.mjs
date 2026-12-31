import { randomInt } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser } from './helpers.mjs';

// Importação do NF-e 55: compras (entrada direta com custo), vendas, transferências, devoluções e
// outras saídas, pela direção do CNPJ e pelo CFOP. Notas montadas à mão. Os produtos nascem das
// NFC-e (seedProducts importa uma da filial 1 com os itens), como no arquivo de verdade.

let a;
let b;
let job;
const XML = `<nfeProc versao="4.00">${'<w/>'.repeat(40)}</nfeProc>`;
const key = () => {
  const digits = Array.from({ length: 44 }, () => randomInt(10));
  // Modelo 55 nas posições 21 e 22 da chave.
  digits[20] = 5;
  digits[21] = 5;
  return digits.join('');
};
/** Chave com o dígito verificador (módulo 11), como a nota de compra exige. */
function validKey() {
  const base = key().slice(0, 43);
  let weight = 2;
  let sum = 0;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    sum += Number(base[i]) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const dv = 11 - (sum % 11);
  return base + String(dv >= 10 ? 0 : dv);
}
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asWorker = (sql, params) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'import', true)"), sql, params);
/** NFC-e da filial 1 com os itens: cria os produtos (código anterior e GTIN), como a importação faz. */
async function seedProducts(items) {
  const raw = key();
  const note = {
    access_key: raw.slice(0, 20) + '65' + raw.slice(22), model: '65', series: 900, number: randomInt(1, 1e6),
    emitted_at: '2026-01-02T10:00:00-03:00', environment: '1', status_code: '100', protocol: '135260000000001',
    issuer: { cnpj: a.branch1.cnpj, name: 'Filial 1', uf: 'SP' },
    items: items.map((it, i) => ({ line: i + 1, code: it.code, gtin: it.gtin ?? null, name: it.name ?? 'Produto', quantity: 1, unit_price: 1, discount: 0, total: 1, cfop: '5102' })),
    payments: [], subtotal: items.length, discount: 0, total: items.length, change: 0, xml: XML,
  };
  const [{ r }] = await asWorker('SELECT app.import_nfce($1, $2, $3::jsonb) AS r', [job, 'semente.xml', JSON.stringify(note)]);
  if (r.result !== 'imported') throw new Error(JSON.stringify(r));
}
const importNfe = (note, entry = 'nfe.xml') => asWorker('SELECT app.import_nfe($1, $2, $3::jsonb) AS r', [job, entry, JSON.stringify(note)]).then((r) => r[0].r);

const supplierCnpj = branchCnpj(randomRoot(), 1);
const companyCustomer = branchCnpj(randomRoot(), 1);
const party = (cnpj, name) => ({ cnpj, name, uf: 'SP', city_code: '3550308', city: 'São Paulo', postal_code: '01001000', street: 'Rua X', number: '1' });

function item(overrides = {}) {
  return {
    line: 1, code: `F${randomInt(1e9)}`, gtin: null, tax_gtin: null, name: 'Item de compra', ncm: '30049099', unit: 'CX', quantity: 2,
    unit_price: 10, products_value: 20, discount: 0, freight: 2, insurance: 0, other: 0, ipi: 0, st: 0, fcp_st: 0, total: 20, cfop: '5102',
    batches: [], ...overrides,
  };
}
function nfe(overrides = {}) {
  return {
    access_key: key(), model: '55', series: 1, number: randomInt(1, 1e6), emitted_at: '2026-05-10T10:00:00-03:00', environment: '1',
    status_code: '100', protocol: '135260000000009', operation: '1',
    issuer: party(supplierCnpj, 'DISTRIBUIDORA TESTE SA'), dest: party(a.branch1.cnpj, 'Filial'),
    items: [item()], payments: [], subtotal: 20, discount: 0, total: 22, change: 0, xml: XML,
    ...overrides,
  };
}
const balance = async (productId, branchId) => Number((await ownerPool.query(
  'SELECT COALESCE(sum(quantity), 0) AS q FROM stock_balance WHERE product_id = $1 AND branch_id = $2 AND deleted_at IS NULL', [productId, branchId],
)).rows[0].q);
const noteByKey = async (k) => (await ownerPool.query('SELECT * FROM imported_stock_note WHERE access_key = $1', [k])).rows[0];
const itemsOf = async (noteId) => (await ownerPool.query('SELECT * FROM imported_stock_note_item WHERE note_id = $1 ORDER BY line', [noteId])).rows;
const costOf = async (productId, branchId) => (await ownerPool.query(
  'SELECT average_cost FROM product_cost WHERE product_id = $1 AND branch_id = $2 AND deleted_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1',
  [productId, branchId],
)).rows[0]?.average_cost ?? null;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // b.admin faz as vezes do administrador da plataforma nestes testes.
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [b.admin.id]);
  job = (await asUser(a.admin, 'SELECT app.create_document_import($1, $2) AS id', ['nfe.zip', 10]))[0].id;
  await asUser(a.admin, 'SELECT app.document_import_part($1, 1, 10)', [job]);
  await asUser(a.admin, 'SELECT app.complete_document_import($1)', [job]);
  for (let i = 0; i < 50; i += 1) {
    const claimed = (await asWorker('SELECT app.claim_document_import() AS j'))[0].j;
    if (!claimed || claimed.id === job) break;
    await asWorker('SELECT app.document_import_progress($1, NULL, $2, NULL)', [claimed.id, 'done']);
  }
});
afterAll(closePools);

describe('compra recebida', () => {
  const code = `C${randomInt(1e9)}`;
  const boxGtin = gtin();
  let first;
  let productId;

  const bonusGtin = gtin();

  it('entra no estoque com fornecedor, produto que já existe pelo GTIN, vínculo do código, custo e lotes', async () => {
    await seedProducts([{ code: `S${randomInt(1e9)}`, gtin: boxGtin }, { code: `S${randomInt(1e9)}`, gtin: bonusGtin }]);
    first = nfe({
      items: [
        item({ code, gtin: boxGtin, batches: [{ number: 'L1', quantity: 2, manufactured_on: '2026-01-01', expires_on: '2027-01-01' }] }),
        item({ line: 2, code: `${code}-B`, gtin: bonusGtin, cfop: '5910', products_value: 5, freight: 0, total: 5, quantity: 1 }),
      ],
    });
    expect(await importNfe(first)).toMatchObject({ result: 'imported', kind: 'purchase' });
    const note = await noteByKey(first.access_key);
    expect(note).toMatchObject({ kind: 'purchase', own_issued: false, branch_id: a.branch1.id, party_document: supplierCnpj, counterpart_branch_id: null });
    const supplier = (await ownerPool.query('SELECT * FROM supplier WHERE id = $1', [note.supplier_id])).rows[0];
    expect([supplier.cnpj, supplier.legal_name, supplier.economic_group_id]).toEqual([supplierCnpj, 'DISTRIBUIDORA TESTE SA', a.group.id]);
    const items = await itemsOf(note.id);
    productId = items[0].product_id;
    expect(items.map((i) => [i.supplier_code, Number(i.quantity), i.unit_cost === null ? null : Number(i.unit_cost)])).toEqual([
      [code, 2, 11], [`${code}-B`, 1, null],
    ]);
    expect(items[0].batches).toEqual([{ number: 'L1', quantity: 2, manufactured_on: '2026-01-01', expires_on: '2027-01-01' }]);
    expect((await ownerPool.query('SELECT code, is_internal FROM product_barcode WHERE product_id = $1', [productId])).rows).toEqual([{ code: boxGtin, is_internal: false }]);
    // O produto é o da NFC-e (tem o código anterior): a compra não cria outro.
    expect((await ownerPool.query('SELECT legacy_code IS NOT NULL AS seeded FROM product WHERE id = $1', [productId])).rows[0]).toEqual({ seeded: true });
    expect((await ownerPool.query('SELECT supplier_code FROM product_supplier WHERE product_id = $1 AND supplier_id = $2', [productId, note.supplier_id])).rows)
      .toEqual([{ supplier_code: code }]);
    // A NFC-e semente vendeu 1 de cada.
    expect(await balance(productId, a.branch1.id)).toBe(1);
    expect(await balance(items[1].product_id, a.branch1.id)).toBe(0);
    // Bonificação (5910) entra no estoque, sem custo.
    expect(Number(await costOf(productId, a.branch1.id))).toBe(11);
    expect(await costOf(items[1].product_id, a.branch1.id)).toBeNull();
    const movement = (await ownerPool.query('SELECT movement_type, occurred_at FROM stock_movement WHERE product_id = $1 AND imported_stock_item_id IS NOT NULL ORDER BY occurred_at LIMIT 1', [productId])).rows[0];
    expect(movement.movement_type).toBe('import');
    expect(movement.occurred_at.toISOString()).toBe('2026-05-10T13:00:00.000Z');
    // Fora do SNGPC.
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM sngpc_movement WHERE product_id = $1', [productId])).rows[0].n).toBe(0);
  });

  it('próxima compra acha pelo vínculo; custo da mais recente vale, a mais antiga não troca; fracionamento do vínculo', async () => {
    const newer = nfe({ emitted_at: '2026-06-10T10:00:00-03:00', items: [item({ code, products_value: 30, freight: 0, quantity: 2 })] });
    await importNfe(newer);
    expect((await itemsOf((await noteByKey(newer.access_key)).id))[0].product_id).toBe(productId);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(15);
    const older = nfe({ emitted_at: '2026-04-10T10:00:00-03:00', items: [item({ code, products_value: 100, freight: 0, quantity: 2 })] });
    await importNfe(older);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(15);
    expect(await balance(productId, a.branch1.id)).toBe(5);
    // Caixa com 10 unidades: o vínculo diz o fracionamento.
    await ownerPool.query('UPDATE product_supplier SET fraction_quantity = 10 WHERE product_id = $1 AND supplier_code = $2', [productId, code]);
    const boxed = nfe({ emitted_at: '2026-07-10T10:00:00-03:00', items: [item({ code, products_value: 50, freight: 0, quantity: 1 })] });
    await importNfe(boxed);
    expect(Number((await itemsOf((await noteByKey(boxed.access_key)).id))[0].quantity)).toBe(10);
    expect(await balance(productId, a.branch1.id)).toBe(15);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(5);
  });

  it('produto que exige lote na filial entra e sai sem lote (o histórico não vira saldo por lote)', async () => {
    const tracked = `${code}-L`;
    const trackedGtin = gtin();
    await seedProducts([{ code: `S${randomInt(1e9)}`, gtin: trackedGtin }]);
    const first = nfe({ items: [item({ code: tracked, gtin: trackedGtin, quantity: 3 })] });
    await importNfe(first);
    const trackedId = (await itemsOf((await noteByKey(first.access_key)).id))[0].product_id;
    await ownerPool.query(
      `INSERT INTO product_branch_status (economic_group_id, product_id, branch_id, tracks_batches) VALUES ($1, $2, $3, true)
       ON CONFLICT DO NOTHING`, [a.group.id, trackedId, a.branch1.id],
    );
    await ownerPool.query('UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2', [trackedId, a.branch1.id]);
    expect(await importNfe(nfe({ items: [item({ code: tracked, quantity: 2 })] }))).toMatchObject({ result: 'imported' });
    expect(await balance(trackedId, a.branch1.id)).toBe(4);
  });

  it('GTIN de produto que já existe liga a ele, pelo código da unidade tributável também', async () => {
    const known = gtin();
    const client = await ownerPool.connect();
    let existing;
    try {
      await client.query('BEGIN');
      existing = (await client.query(
        "INSERT INTO product (economic_group_id, display_name) VALUES ($1, 'Já cadastrado') RETURNING id", [a.group.id],
      )).rows[0].id;
      await client.query('SELECT app.insert_product_barcode($1, $2, $3, false, true, true, true, NULL, NULL)', [a.group.id, existing, known]);
      await client.query('COMMIT');
    } finally {
      client.release();
    }
    const other = `${code}-T`;
    // GTIN do item inválido; o da unidade tributável acha o produto.
    const note = nfe({ items: [item({ code: other, gtin: '7890000000001', tax_gtin: known })] });
    await importNfe(note);
    expect((await itemsOf((await noteByKey(note.access_key)).id))[0].product_id).toBe(existing);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_supplier WHERE product_id = $1 AND supplier_code = $2', [existing, other])).rows[0].n).toBe(1);
  });

  it('custo de uma compra lançada no próprio sistema não é trocado pela importada', async () => {
    // Na filial 2 o custo é por filial: entra o da compra importada.
    const note = nfe({ dest: party(a.branch2.cnpj, 'Filial 2'), emitted_at: '2026-08-10T10:00:00-03:00', items: [item({ code, products_value: 70, freight: 0, quantity: 1 })] });
    await importNfe(note);
    expect(Number(await costOf(productId, a.branch2.id))).toBe(7);
    // Compra lançada no próprio sistema na filial 2 (montada direto no banco).
    const supplierId = (await noteByKey(note.access_key)).supplier_id;
    const invoice = (await ownerPool.query(
      `INSERT INTO purchase_invoice (economic_group_id, branch_id, supplier_id, access_key, series, number, issued_at, operation_type,
         purpose, environment, protocol_number, authorized_at, emitter_cnpj, emitter_name, products_total, invoice_total, status)
       VALUES ($1, $2, $3, $4, 1, 1, now(), 1, 1, 1, '135260000000077', now(), $5, 'DISTRIBUIDORA TESTE SA', 1, 1, 'posted') RETURNING id`,
      [a.group.id, a.branch2.id, supplierId, validKey(), supplierCnpj],
    )).rows[0].id;
    const invoiceItem = (await ownerPool.query(
      `INSERT INTO purchase_invoice_item (economic_group_id, branch_id, invoice_id, item_number, supplier_code, description, cfop, unit,
         quantity, unit_price, products_value, product_id, match_source)
       VALUES ($1, $2, $3, 1, $4, 'Item', '5102', 'UN', 1, 1, 1, $5, 'manual') RETURNING id`,
      [a.group.id, a.branch2.id, invoice, code, productId],
    )).rows[0].id;
    await ownerPool.query(
      `INSERT INTO product_cost (economic_group_id, branch_id, product_id, average_cost, stock_before, entry_quantity, entry_cost, purchase_invoice_item_id)
       VALUES ($1, $2, $3, 1.5, 0, 1, 1.5, $4)`,
      [a.group.id, a.branch2.id, productId, invoiceItem],
    );
    const newer = nfe({ dest: party(a.branch2.cnpj, 'Filial 2'), emitted_at: '2026-10-10T10:00:00-03:00', items: [item({ code, products_value: 80, freight: 0, quantity: 1 })] });
    await importNfe(newer);
    expect(Number(await costOf(productId, a.branch2.id))).toBe(1.5);
  });

  it('cancelamento devolve o estoque e tira o custo da compra cancelada', async () => {
    const before = await balance(productId, a.branch1.id);
    const cancelable = nfe({ emitted_at: '2026-09-10T10:00:00-03:00', items: [item({ code, products_value: 90, freight: 0, quantity: 1 })] });
    await importNfe(cancelable);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(9);
    expect(await balance(productId, a.branch1.id)).toBe(before + 10);
    await asWorker('SELECT app.import_nfce_cancel($1, $2, $3, $4)', [job, 'canc.xml', cancelable.access_key, '2026-09-11T10:00:00-03:00']);
    expect((await noteByKey(cancelable.access_key)).canceled_at).not.toBeNull();
    expect(await balance(productId, a.branch1.id)).toBe(before);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(5);
    // Cancelar de novo não devolve duas vezes.
    await asWorker('SELECT app.import_nfce_cancel($1, $2, $3, $4)', [job, 'canc2.xml', cancelable.access_key, null]);
    expect(await balance(productId, a.branch1.id)).toBe(before);
    const result = (await ownerPool.query("SELECT model, result FROM document_import_note WHERE entry_name = 'canc.xml' AND import_id = $1", [job])).rows[0];
    expect(result).toEqual({ model: '55', result: 'canceled' });
    // Com a de setembro cancelada, uma de agosto passa a ser a mais recente que vale.
    const august = nfe({ emitted_at: '2026-08-20T10:00:00-03:00', items: [item({ code, products_value: 60, freight: 0, quantity: 1 })] });
    await importNfe(august);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(6);
    // Cancelar uma compra cujo custo já foi substituído por outra mais nova não mexe no custo.
    const late = nfe({ emitted_at: '2026-11-01T10:00:00-03:00', items: [item({ code, products_value: 40, freight: 0, quantity: 1 })] });
    await importNfe(late);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(4);
    await asWorker('SELECT app.import_nfce_cancel($1, $2, $3, $4)', [job, 'canc3.xml', august.access_key, null]);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(4);
  });
});

describe('notas emitidas pelo cliente', () => {
  const ownCode = `P${randomInt(1e9)}`;
  const own = (overrides = {}) => nfe({ issuer: party(a.branch1.cnpj, 'Filial 1'), ...overrides });
  const productByCode = async () => (await ownerPool.query('SELECT id FROM product WHERE economic_group_id = $1 AND legacy_code = $2', [a.group.id, ownCode])).rows[0]?.id;

  it('venda a empresa vira venda importada (modelo 55) com o cliente e baixa o estoque', async () => {
    await seedProducts([{ code: ownCode, name: 'Produto próprio' }]);
    const sale = own({
      dest: { ...party(companyCustomer, 'CLINICA EXEMPLO LTDA') },
      items: [item({ code: ownCode, name: 'Produto próprio', cfop: '5102', quantity: 3, unit_price: 10, total: 30 })],
      payments: [{ type: '15', amount: 30 }], subtotal: 30, total: 30,
    });
    expect(await importNfe(sale)).toMatchObject({ result: 'imported', kind: 'sale' });
    const row = (await ownerPool.query('SELECT * FROM imported_sale WHERE access_key = $1', [sale.access_key])).rows[0];
    expect([row.model, row.branch_id, Number(row.total)]).toEqual(['55', a.branch1.id, 30]);
    const customer = (await ownerPool.query('SELECT document, name, person_type FROM customer WHERE id = $1', [row.customer_id])).rows[0];
    expect(customer).toEqual({ document: companyCustomer, name: 'CLINICA EXEMPLO LTDA', person_type: 'company' });
    expect(await balance(await productByCode(), a.branch1.id)).toBe(-4);
    expect(await noteByKey(sale.access_key)).toBeUndefined();
    // O preço do produto só acompanha as NFC-e (modelo 65), não a venda em NF-e.
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_price WHERE imported_sale_id = $1', [row.id])).rows[0].n).toBe(0);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_import_price_mark WHERE last_sale_id = $1', [row.id])).rows[0].n).toBe(0);
  });

  it('transferência entre filiais tira de uma e põe na outra; filial nova da mesma raiz espera a plataforma', async () => {
    const transfer = own({ dest: party(a.branch2.cnpj, 'Filial 2'), items: [item({ code: ownCode, cfop: '5152', quantity: 4, total: 40 })] });
    expect(await importNfe(transfer)).toMatchObject({ result: 'imported', kind: 'transfer' });
    const note = await noteByKey(transfer.access_key);
    expect(note).toMatchObject({ kind: 'transfer', own_issued: true, branch_id: a.branch1.id, counterpart_branch_id: a.branch2.id });
    const productId = await productByCode();
    expect(await balance(productId, a.branch1.id)).toBe(-8);
    expect(await balance(productId, a.branch2.id)).toBe(4);
    const newCnpj = branchCnpj(a.root, 9);
    const toNew = own({ dest: party(newCnpj, 'Filial nova'), items: [item({ code: ownCode, cfop: '5152', quantity: 1, total: 10 })] });
    expect(await importNfe(toNew)).toMatchObject({ result: 'waiting', reason: expect.stringContaining('administrador da plataforma') });
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM branch WHERE cnpj = $1', [newCnpj])).rows[0].n).toBe(0);
    // A plataforma cria a filial; a nota volta pela importação dela.
    const pending = (await ownerPool.query('SELECT id FROM import_pending_issuer WHERE economic_group_id = $1 AND cnpj = $2', [a.group.id, newCnpj])).rows[0];
    await asUser(b.admin, "SELECT app.platform_resolve_issuer($1, 'create', '{}'::jsonb)", [pending.id]);
    expect(await importNfe(toNew)).toMatchObject({ result: 'imported', kind: 'transfer' });
    const created = (await ownerPool.query('SELECT b.id, c.economic_group_id FROM branch b JOIN company c ON c.id = b.company_id WHERE b.cnpj = $1', [newCnpj])).rows[0];
    expect(created.economic_group_id).toBe(a.group.id);
    expect(await balance(productId, created.id)).toBe(1);
  });

  it('devolução ao fornecedor e outras saídas baixam; entrada emitida pelo cliente soma', async () => {
    const productId = await productByCode();
    const back = own({ dest: party(supplierCnpj, 'DISTRIBUIDORA TESTE SA'), items: [item({ code: ownCode, cfop: '5202', quantity: 1, total: 10 })] });
    expect(await importNfe(back)).toMatchObject({ kind: 'supplier_return' });
    expect((await noteByKey(back.access_key)).supplier_id).not.toBeNull();
    const loss = own({ dest: party(companyCustomer, 'Alguém'), items: [item({ code: ownCode, cfop: '5927', quantity: 1, total: 10 })] });
    expect(await importNfe(loss)).toMatchObject({ kind: 'other_output' });
    const entry = own({ operation: '0', dest: { cpf: '11144477735', name: 'Consumidor' }, items: [item({ code: ownCode, cfop: '1202', quantity: 2, total: 20 })] });
    expect(await importNfe(entry)).toMatchObject({ kind: 'own_entry' });
    // Depois da semente (-1), da venda (-3) e das transferências (-4 e -1): -9.
    expect(await balance(productId, a.branch1.id)).toBe(-9 - 1 - 1 + 2);
    expect((await noteByKey(entry.access_key)).party_document).toBe('11144477735');
  });

  it('o relatório mostra a última numeração das NF-e emitidas pelo cliente', async () => {
    const special = own({ series: 7, number: 999, dest: party(a.branch2.cnpj, 'Filial 2'), items: [item({ code: ownCode, cfop: '5152', quantity: 1, total: 10 })] });
    await importNfe(special);
    const report = (await asUser(a.admin, 'SELECT app.document_import_report($1) AS r', [job]))[0].r;
    expect(report.last_numbers).toEqual(expect.arrayContaining([expect.objectContaining({ branch_id: a.branch1.id, model: '55', series: 7, last_number: 999 })]));
    // Compra recebida (numeração do fornecedor) não conta como numeração do cliente.
    await importNfe(nfe({ series: 42, number: 4242, dest: party(a.branch2.cnpj, 'Filial 2') }));
    const after = (await asUser(a.admin, 'SELECT app.document_import_report($1) AS r', [job]))[0].r;
    expect(after.last_numbers.some((row) => row.series === 42)).toBe(false);
  });
});

describe('recebidas de terceiros e notas de fora', () => {
  // Código do fornecedor já ligado a um produto (pela primeira compra).
  let linked;
  beforeAll(async () => {
    linked = (await ownerPool.query(
      'SELECT ps.supplier_code FROM product_supplier ps JOIN product p ON p.id = ps.product_id WHERE p.economic_group_id = $1 AND ps.deleted_at IS NULL ORDER BY ps.created_at LIMIT 1',
      [a.group.id],
    )).rows[0].supplier_code;
  });

  it('devolução de cliente (empresa) entra no estoque, sem fornecedor', async () => {
    const returned = gtin();
    await seedProducts([{ code: `S${randomInt(1e9)}`, gtin: returned }]);
    const back = nfe({ issuer: party(companyCustomer, 'CLINICA EXEMPLO LTDA'), items: [item({ gtin: returned, cfop: '5202', quantity: 1 })] });
    expect(await importNfe(back)).toMatchObject({ kind: 'customer_return' });
    const note = await noteByKey(back.access_key);
    expect(note.supplier_id).toBeNull();
    expect(await balance((await itemsOf(note.id))[0].product_id, a.branch1.id)).toBe(0);
  });

  it('nota de fora, de entrada de terceiro, de homologação, sem autorização ou repetida não entra', async () => {
    const outsider = nfe({ dest: party(b.branch1.cnpj, 'Filial de outro cliente') });
    expect(await importNfe(outsider)).toMatchObject({ result: 'ignored', reason: expect.stringContaining('Nenhuma filial do cliente') });
    const thirdEntry = nfe({ operation: '0' });
    expect(await importNfe(thirdEntry)).toMatchObject({ result: 'ignored', reason: expect.stringContaining('entrada emitida por terceiro') });
    expect(await importNfe(nfe({ environment: '2' }))).toMatchObject({ result: 'ignored' });
    expect(await importNfe(nfe({ status_code: '' }))).toMatchObject({ result: 'ignored' });
    const once = nfe({ items: [item({ code: linked })] });
    expect(await importNfe(once)).toMatchObject({ result: 'imported' });
    expect(await importNfe(once)).toMatchObject({ result: 'duplicate' });
    for (const k of [outsider, thirdEntry]) expect(await noteByKey(k.access_key)).toBeUndefined();
    // O relatório conta as ignoradas por motivo.
    const report = (await asUser(a.admin, 'SELECT app.document_import_report($1) AS r', [job]))[0].r;
    expect(report.ignored_reasons).toEqual(expect.arrayContaining([
      { reason: expect.stringContaining('Nenhuma filial do cliente'), total: 1 },
      { reason: 'Nota de homologação, sem valor fiscal.', total: 1 },
    ]));
  });

  it('nota quebrada fica com problema, sem parar; só o processamento chama', async () => {
    expect(await importNfe(nfe({ items: [item({ code: linked, quantity: 0 })] }))).toMatchObject({ result: 'failed', code: 'FA743' });
    expect(await importNfe(nfe({ model: '65' }))).toMatchObject({ result: 'failed', code: 'FA743' });
    await expect(asUser(a.admin, 'SELECT app.import_nfe($1, $2, $3::jsonb)', [job, 'x', JSON.stringify(nfe())])).rejects.toSatisfy(hasCode('FA002'));
  });

  it('natureza pelo CFOP', async () => {
    const kinds = (await ownerPool.query(
      `SELECT c, app.import_cfop_kind(c) AS k FROM unnest(ARRAY['5102','6108','5405','5656','5152','5409','5202','6411','5910','5927',NULL,'99']) c`,
    )).rows.map((r) => r.k);
    expect(kinds).toEqual(['sale', 'sale', 'sale', 'sale', 'transfer', 'transfer', 'return', 'return', 'other', 'other', 'other', 'other']);
  });
});

describe('natureza pelo cadastro de operações', () => {
  it('vale a operação ativa do grupo que tem o CFOP; fora do cadastro ou inativa, a regra fixa', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const kind = (cfop, group = a.group.id) =>
        client.query('SELECT app.import_cfop_kind($1, $2) AS k', [group, cfop]).then((r) => r.rows[0].k);
      const operation = async (name, direction, kindCode, cfops, active = true) => {
        const { rows: [op] } = await client.query(
          'INSERT INTO fiscal_operation (economic_group_id, name, direction, kind, is_active) VALUES ($1, $2, $3, $4, $5) RETURNING id',
          [a.group.id, name, direction, kindCode, active]);
        for (const cfop of cfops) {
          await client.query('INSERT INTO fiscal_operation_cfop (economic_group_id, operation_id, cfop) VALUES ($1, $2, $3)', [a.group.id, op.id, cfop]);
        }
        return op.id;
      };
      // Com o cadastro como nasce, o resultado é o da regra fixa.
      expect(await Promise.all(['5102', '1102', '5202', '1202', '5152', '1409', '5910', '5949', null].map((c) => kind(c))))
        .toEqual(['sale', 'sale', 'return', 'return', 'transfer', 'transfer', 'other', 'other', 'other']);
      // 5949 e 5910 são "other" na regra fixa; 5117 é "sale". O cadastro muda os três.
      await operation('Venda fora do padrão', 'exit', 'sale', ['5949']);
      await operation('Devolução especial', 'exit', 'purchase_return', ['5910']);
      const consumption = await operation('Remessa de consumo', 'exit', 'consumption', ['5117']);
      expect(await kind('5949')).toBe('sale');
      expect(await kind('5910')).toBe('return');
      expect(await kind('5117')).toBe('other');
      // Operação inativa não vale: volta a regra fixa. Outro grupo não é afetado.
      await client.query('UPDATE fiscal_operation SET is_active = false WHERE id = $1', [consumption]);
      expect(await kind('5117')).toBe('sale');
      expect(await kind('5949', b.group.id)).toBe('other');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('consulta das notas importadas', () => {
  let branch2User;

  beforeAll(async () => {
    // Usuário com stock.view só na filial 2.
    const role = (await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, 'Estoque filial 2') RETURNING id", [a.group.id])).rows[0].id;
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'stock.view'", [role]);
    branch2User = (await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Estoquista 2') RETURNING *", [a.group.id])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [branch2User.id, a.branch2.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [branch2User.id, role, a.branch2.id]);
  });

  it('lista por natureza e filial (a transferência aparece nas duas); cada um vê as filiais dele', async () => {
    const purchases = await asUser(a.admin, "SELECT * FROM app.list_imported_notes(NULL, NULL, NULL, 'purchase')");
    expect(purchases.length).toBeGreaterThan(3);
    expect(new Set(purchases.map((r) => r.kind))).toEqual(new Set(['purchase']));
    expect(purchases[0]).toMatchObject({ party_document: supplierCnpj, item_count: expect.any(Number) });
    const atBranch2 = await asUser(a.admin, 'SELECT * FROM app.list_imported_notes($1)', [a.branch2.id]);
    const transfer = atBranch2.find((r) => r.kind === 'transfer');
    expect(transfer).toMatchObject({ branch_id: a.branch1.id, counterpart_branch_name: a.branch2.name });
    const mine = await asUser(branch2User, 'SELECT * FROM app.list_imported_notes()');
    expect(mine.length).toBeGreaterThan(0);
    expect(mine.every((r) => r.branch_id === a.branch2.id || r.kind === 'transfer')).toBe(true);
    expect(mine.some((r) => r.kind === 'transfer' && r.counterpart_branch_name === a.branch2.name)).toBe(true);
    expect(await asUser(a.oneBranchUser, 'SELECT * FROM app.list_imported_notes()')).toEqual([]);
    expect(await asUser(b.admin, 'SELECT * FROM app.list_imported_notes()')).toEqual([]);
    const window = await asUser(a.admin, "SELECT * FROM app.list_imported_notes(NULL, '2026-05-10', '2026-05-10', 'purchase')");
    expect(window.length).toBeGreaterThan(0);
    expect(window.every((r) => r.emitted_at.toISOString().startsWith('2026-05-10'))).toBe(true);
  });

  it('detalhe com fornecedor, itens (código do fornecedor, quantidades, custo, lotes) e XML só para quem vê', async () => {
    const [row] = await asUser(a.admin, "SELECT id FROM app.list_imported_notes($1, '2026-05-10', '2026-05-10', 'purchase') WHERE branch_id = $1 ORDER BY number LIMIT 1", [a.branch1.id]);
    const detail = (await asUser(a.admin, 'SELECT app.imported_note_detail($1) AS d', [row.id]))[0].d;
    expect(detail).toMatchObject({ kind: 'purchase', supplier_name: 'DISTRIBUIDORA TESTE SA', file_name: 'nfe.zip', counterpart_branch_name: null });
    expect(detail.items[0]).toMatchObject({ supplier_code: expect.any(String), note_quantity: expect.any(Number), quantity: expect.any(Number) });
    expect(detail).not.toHaveProperty('xml');
    expect((await asUser(a.admin, 'SELECT app.imported_note_xml($1) AS x', [row.id]))[0].x).toMatchObject({ xml: XML });
    expect((await asUser(b.admin, 'SELECT app.imported_note_detail($1) AS d', [row.id]))[0].d).toBeNull();
    // Compra na filial 1: quem só vê a filial 2 não abre.
    expect((await asUser(branch2User, 'SELECT app.imported_note_xml($1) AS x', [row.id]))[0].x).toBeNull();
  });
});

describe('reprocessar o fracionamento das notas importadas', () => {
  const preview = async (productId) =>
    (await asUser(a.admin, 'SELECT app.imported_fraction_preview() AS p'))[0].p.rows.filter((row) => row.product_id === productId);
  const setFraction = (productId, code, fraction) =>
    ownerPool.query('UPDATE product_supplier SET fraction_quantity = $3 WHERE product_id = $1 AND supplier_code = $2', [productId, code, fraction]);
  const target = (row, extra = {}) => ({ linkId: row.link_id, branchId: row.branch_id, fraction: row.fraction, ...extra });
  const reprocess = (targets, user = a.admin, reason = 'Caixa com 10') =>
    asUser(user, 'SELECT app.reprocess_imported_fractions($1::jsonb, $2) AS r', [JSON.stringify(targets), reason]).then((rows) => rows[0].r);
  /** O custo que a compra nova do pedido procura: o da última entrada. */
  const lastEntryCost = async (productId, branchId) => Number((await ownerPool.query(
    `SELECT c.entry_cost FROM product_cost c WHERE c.product_id = $1 AND c.branch_id = $2 AND c.deleted_at IS NULL AND c.reversal_of IS NULL
        AND NOT EXISTS (SELECT 1 FROM product_cost r WHERE r.reversal_of = c.id) ORDER BY c.created_at DESC, c.id DESC LIMIT 1`,
    [productId, branchId])).rows[0].entry_cost);
  async function newProduct() {
    const barcode = gtin();
    await seedProducts([{ code: `S${randomInt(1e9)}`, gtin: barcode }]);
    const { rows } = await ownerPool.query('SELECT product_id FROM product_barcode WHERE code = $1 AND economic_group_id = $2', [barcode, a.group.id]);
    return { barcode, productId: rows[0].product_id, code: `R${randomInt(1e9)}` };
  }
  const buy = async (product, emittedAt, quantity, value, more = {}) => {
    const note = nfe({
      emitted_at: emittedAt, ...more,
      items: more.items ?? [item({ code: product.code, gtin: product.barcode, quantity, products_value: value, freight: 0 })],
    });
    expect(await importNfe(note)).toMatchObject({ result: 'imported', kind: 'purchase' });
    return note;
  };

  it('acerta quantidade, custo, estoque e o custo das vendas desde a importação; repetir não muda nada', async () => {
    const product = await newProduct();
    const { productId, code, barcode } = product;
    await buy(product, '2026-05-10T10:00:00-03:00', 2, 60);
    const newer = await buy(product, '2026-06-10T10:00:00-03:00', 1, 40, {
      items: [
        item({ code, gtin: barcode, quantity: 1, products_value: 40, freight: 0 }),
        item({ line: 2, code, gtin: barcode, quantity: 1, products_value: 5, freight: 0, cfop: '5910' }),
      ],
    });
    expect(await balance(productId, a.branch1.id)).toBe(3);
    const reference = async () => Number((await ownerPool.query('SELECT reference_cost FROM app.effective_pricing($1, $2)', [productId, a.branch1.id])).rows[0].reference_cost);
    expect(await reference()).toBe(30);
    // Sem fracionamento no vínculo, não há o que corrigir.
    expect(await preview(productId)).toEqual([]);

    await setFraction(productId, code, 10);
    const [row] = await preview(productId);
    expect(row).toMatchObject({
      branch_id: a.branch1.id, supplier_code: code, fraction: 10, fraction_min: 1, fraction_max: 1, notes: 2, checked_items: 0,
      stock_change: 36, stock_now: 3, cost_before: 40, cost_after: 4,
    });

    // Recusas não mudam nada: tela antiga, sem motivo, sem permissão, outro cliente.
    await expect(reprocess([target(row, { fraction: 12 })])).rejects.toSatisfy(hasCode('FA458'));
    await expect(reprocess([target(row)], a.admin, ' ')).rejects.toSatisfy(hasCode('FA302'));
    await expect(reprocess([])).rejects.toSatisfy(hasCode('FA005'));
    await expect(reprocess([target(row)], a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(reprocess([target(row)], b.admin)).rejects.toSatisfy(hasCode('FA002'));
    expect(await balance(productId, a.branch1.id)).toBe(3);

    expect(await reprocess([target(row)])).toEqual({ items: 3, notes: 2, stock_kept: 0 });
    expect(await balance(productId, a.branch1.id)).toBe(39);
    const { rows: items } = await ownerPool.query(
      `SELECT i.quantity, i.unit_cost FROM imported_stock_note_item i JOIN imported_stock_note n ON n.id = i.note_id
        WHERE i.product_id = $1 ORDER BY n.emitted_at, i.line`, [productId]);
    expect(items.map((i) => [Number(i.quantity), i.unit_cost === null ? null : Number(i.unit_cost)])).toEqual([[20, 3], [10, 4], [10, null]]);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(4);
    expect(await lastEntryCost(productId, a.branch1.id)).toBe(4);
    expect(await reference()).toBe(3);
    // O registro original fica; o certo dele está no recálculo, que o painel usa.
    const { rows: restated } = await ownerPool.query(
      `SELECT c.average_cost AS wrong, r.average_cost AS "right" FROM product_cost c
         JOIN product_cost_restatement r ON r.product_cost_id = c.id AND r.deleted_at IS NULL
        WHERE c.product_id = $1 AND c.created_at < (SELECT max(created_at) FROM product_cost WHERE product_id = $1) ORDER BY c.created_at, c.id`, [productId]);
    expect(restated.map((r) => [Number(r.wrong), Number(r.right)])).toEqual([[30, 3], [40, 4]]);

    const detail = (await asUser(a.admin, 'SELECT app.imported_note_detail($1) AS d', [(await noteByKey(newer.access_key)).id]))[0].d;
    expect(detail.items[0].correction).toMatchObject({ quantity_before: 1, cost_before: 40, reason: 'CAIXA COM 10', stock_changed: true });
    // Auditoria do produto: uma linha por item de nota, com quem, o antes, o depois e o motivo.
    const history = (user) => asUser(user, 'SELECT app.product_imported_fraction_history($1) AS h', [productId]).then((rows) => rows[0].h);
    const audit = await history(a.admin);
    expect(audit).toHaveLength(3);
    expect(audit.find((e) => e.cost_before === 40)).toMatchObject({
      branch_name: a.branch1.name, supplier_code: code, fraction_before: 1, fraction: 10, quantity_before: 1, quantity_after: 10,
      cost_after: 4, stock_changed: true, reason: 'CAIXA COM 10', author: expect.any(String),
    });
    expect(await history(b.admin)).toEqual([]);
    expect(await preview(productId)).toEqual([]);
    await expect(reprocess([target(row)])).rejects.toSatisfy(hasCode('FA458'));

    // Corrigir de novo parte do que valia; cancelar a nota mais nova devolve o estoque e o custo da anterior.
    await setFraction(productId, code, 20);
    await reprocess([target((await preview(productId))[0])]);
    expect(await balance(productId, a.branch1.id)).toBe(79);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(2);
    await asWorker('SELECT app.import_nfce_cancel($1, $2, $3, $4)', [job, 'canc-frac.xml', newer.access_key, '2026-06-11T10:00:00-03:00']);
    expect(await balance(productId, a.branch1.id)).toBe(39);
    expect(Number(await costOf(productId, a.branch1.id))).toBe(1.5);
  });

  it('nota antiga corrigida não troca o custo da mais nova, de outro código', async () => {
    const product = await newProduct();
    await buy(product, '2026-05-10T10:00:00-03:00', 1, 30);
    await buy({ ...product, code: `${product.code}-N` }, '2026-06-10T10:00:00-03:00', 1, 7);
    await setFraction(product.productId, product.code, 10);
    const rows = await preview(product.productId);
    expect(rows).toHaveLength(1);
    expect(await reprocess(rows.map((row) => target(row)))).toEqual({ items: 1, notes: 1, stock_kept: 0 });
    expect(Number(await costOf(product.productId, a.branch1.id))).toBe(7);
    expect(await lastEntryCost(product.productId, a.branch1.id)).toBe(7);
    expect(await balance(product.productId, a.branch1.id)).toBe(10);
  });

  it('fracionamento que veio do código de barras fica como está enquanto o vínculo não tem o seu', async () => {
    const product = await newProduct();
    await ownerPool.query('UPDATE product_barcode SET fraction_quantity = 10 WHERE product_id = $1 AND code = $2', [product.productId, product.barcode]);
    await buy(product, '2026-05-10T10:00:00-03:00', 2, 60);
    expect(await balance(product.productId, a.branch1.id)).toBe(19);
    expect(await preview(product.productId)).toEqual([]);
  });

  it('saldo já contado depois da nota não muda: só o custo', async () => {
    const product = await newProduct();
    await buy(product, '2026-05-10T10:00:00-03:00', 1, 30);
    await ownerPool.query(
      `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason)
       VALUES ($1, $2, $3, 'inventory', 25, 'Contagem')`, [a.group.id, a.branch1.id, product.productId]);
    // Na filial 2, o inventário de abertura aplicado vale mesmo para o produto que bateu.
    await buy(product, '2026-05-10T10:00:00-03:00', 1, 30, { dest: party(a.branch2.cnpj, 'Filial 2') });
    await ownerPool.query(
      `INSERT INTO stock_count (economic_group_id, branch_id, status, cutoff_at, created_by, applied_at, applied_by)
       VALUES ($1, $2, 'applied', now(), $3, now(), $3)`, [a.group.id, a.branch2.id, a.admin.id]);
    await setFraction(product.productId, product.code, 10);
    const rows = await preview(product.productId);
    expect(rows.map((row) => [row.checked_items, row.stock_change])).toEqual([[1, 0], [1, 0]]);
    expect(await reprocess(rows.map((row) => target(row)))).toEqual({ items: 2, notes: 2, stock_kept: 2 });
    expect(await balance(product.productId, a.branch1.id)).toBe(25);
    expect(await balance(product.productId, a.branch2.id)).toBe(1);
    expect(Number(await costOf(product.productId, a.branch1.id))).toBe(3);
    expect(Number(await costOf(product.productId, a.branch2.id))).toBe(3);
  });
});

describe('nome do produto no fornecedor pelas notas importadas', () => {
  const nameOf = async (code) => (await ownerPool.query('SELECT supplier_description AS name FROM product_supplier WHERE supplier_code = $1', [code])).rows[0].name;

  it('o código fica com o nome da nota mais recente', async () => {
    const barcode = gtin();
    const code = `N${randomInt(1e9)}`;
    await seedProducts([{ code: `S${randomInt(1e9)}`, gtin: barcode }]);
    const buy = (emittedAt, name) => importNfe(nfe({ emitted_at: emittedAt, items: [item({ code, gtin: barcode, name })] }));
    await buy('2026-06-10T10:00:00-03:00', 'Magnum Dark 18x80ml');
    expect(await nameOf(code)).toBe('MAGNUM DARK 18X80ML');
    await buy('2026-05-10T10:00:00-03:00', 'Nome antigo');
    expect(await nameOf(code)).toBe('MAGNUM DARK 18X80ML');
    await buy('2026-07-10T10:00:00-03:00', 'Magnum Dark CX 18');
    expect(await nameOf(code)).toBe('MAGNUM DARK CX 18');
  });

  it('notas já importadas: o nome vem do XML guardado, pelo número do item', async () => {
    const [one, two] = [gtin(), gtin()];
    const code = `X${randomInt(1e9)}`;
    await seedProducts([{ code: `S${randomInt(1e9)}`, gtin: one }, { code: `S${randomInt(1e9)}`, gtin: two }]);
    const xml = `<nfeProc><NFe><infNFe><det nItem="1"><prod><cProd>${code}</cProd><xProd>Sorvete J&amp;amp;J  "Dark"</xProd></prod></det>`
      + `<det nItem="2"><prod><cProd>${code}-2</cProd><xProd>Pistache 18x80ml</xProd></prod></det></infNFe></NFe></nfeProc>`;
    // Importadas como antes: sem o nome no item.
    await importNfe(nfe({ xml, items: [item({ code, gtin: one, name: null }), item({ line: 2, code: `${code}-2`, gtin: two, name: null })] }));
    expect(await nameOf(code)).toBeNull();
    const migration = readFileSync(new URL('../migrations/0373_imported_supplier_name.sql', import.meta.url), 'utf8');
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query('ALTER TABLE imported_stock_note_item DISABLE TRIGGER block_immutable_columns');
      await client.query(migration.split('-- backfill:start')[1].split('-- backfill:end')[0]);
      await client.query('ALTER TABLE imported_stock_note_item ENABLE TRIGGER block_immutable_columns');
      const { rows } = await client.query('SELECT supplier_description AS name FROM product_supplier WHERE supplier_code LIKE $1 ORDER BY supplier_code', [`${code}%`]);
      expect(rows.map((row) => row.name)).toEqual(['SORVETE J&J "DARK"', 'PISTACHE 18X80ML']);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
