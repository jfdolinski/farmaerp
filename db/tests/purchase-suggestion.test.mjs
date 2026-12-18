import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Estoque, fase 5: sugestão de compra pelo mínimo e máximo gravados.

let a;
let b;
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
/** Como a API, com o usuário informado, gravando de verdade. */
async function run(user, work) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    const result = await work(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const XML = () => `<nfeProc>${tag()}</nfeProc>`;
/** Nota de compra de um item, emitida `daysAgo` dias atrás. Devolve o id da nota. */
async function invoice(client, emitter, product, { quantity, unitPrice, daysAgo = 2, supplierCode }) {
  const number = randomInt(1, 999_999_999);
  const issued = new Date(Date.now() - daysAgo * 86400000).toISOString();
  const value = (quantity * unitPrice).toFixed(2);
  const xml = XML();
  const data = {
    accessKey: accessKey(emitter.cnpj, number), series: 1, number, issuedAt: issued, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: issued, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitter.cnpj, legalName: emitter.name, state: 'SP' },
    totals: { products: value, invoice: value },
    items: [{
      number: 1, supplierCode, barcode: product.code, description: 'ITEM DE TESTE', ncm: '30049099', cfop: '6102', unit: 'CX',
      quantity: quantity.toFixed(4), unitPrice: String(unitPrice), productsValue: value, batches: [],
    }],
  };
  return (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), xml, createHash('sha256').update(xml).digest('hex'),
  ])).rows[0].id;
}
async function product(name) {
  const code = gtin();
  const id = await run(a.admin, async (client) =>
    (await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode: code })])).rows[0].id);
  return { id, code };
}
const level = (prod, minimum, maximum, branch = a.branch1.id, locked = false) => ownerPool.query(
  'INSERT INTO product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum, locked) VALUES ($1, $2, $3, $4, $5, $6)',
  [a.group.id, branch, prod.id, minimum, maximum, locked]);
const receive = (prod, quantity, branch = a.branch1.id) => ownerPool.query(
  "INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at) VALUES ($1, $2, $3, 'adjustment', $4, 'teste da sugestão', now())",
  [a.group.id, branch, prod.id, quantity]);
const suggest = async (user = a.admin, { branch = a.branch1.id, supplier = null, without = false, search = null } = {}) =>
  run(user, async (client) => (await client.query('SELECT app.purchase_suggestion($1, $2, $3, $4) AS r', [branch, supplier, without, search])).rows[0].r);
const row = (result, prod) => result.products.find((item) => item.id === prod.id);

let supplierOne;
let supplierTwo;
let pLow;
let pOk;
let pAtMin;
let pCovered;
let pOldInvoice;
let pBlocked;
let supplierOneId;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Gerente ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2), ($1, $3)', [manager.id, a.branch1.id, a.branch2.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
  supplierOne = { cnpj: branchCnpj(randomRoot(), 1), name: `DISTRIBUIDORA UM ${tag()} LTDA`.toUpperCase() };
  supplierTwo = { cnpj: branchCnpj(randomRoot(), 1), name: `DISTRIBUIDORA DOIS ${tag()} LTDA` };
  [pLow, pOk, pAtMin, pCovered, pOldInvoice, pBlocked] = await Promise.all(
    ['Abaixo', 'Dentro', 'No mínimo', 'Coberto', 'Nota antiga', 'Bloqueado'].map((name) => product(name)));

  // pLow: comprado do fornecedor um em caixas de 10 a R$ 105 a caixa (entram 10, custo 10,50 a unidade).
  await run(a.admin, async (client) => {
    const id = await invoice(client, supplierOne, pLow, { quantity: 1, unitPrice: 105, supplierCode: 'UM-LOW' });
    const relation = (await client.query('SELECT product_supplier_id AS id FROM purchase_invoice_item WHERE invoice_id = $1', [id])).rows[0].id;
    await client.query('SELECT app.update_product_supplier($1, 10)', [relation]);
    await postInvoice(client, id);
  });
  supplierOneId = (await ownerPool.query('SELECT id FROM supplier WHERE cnpj = $1 AND economic_group_id = $2', [supplierOne.cnpj, a.group.id])).rows[0].id;
  // E há 2 unidades a caminho, numa nota do fornecedor dois ainda em conferência.
  await run(a.admin, (client) => invoice(client, supplierTwo, pLow, { quantity: 2, unitPrice: 11, supplierCode: 'DOIS-LOW' }));
  await level(pLow, 15, 30);

  await receive(pOk, 7);
  await level(pOk, 5, 10);

  await receive(pAtMin, 5);
  await level(pAtMin, 5, 10, a.branch1.id, true);
  // A outra filial tem o mesmo produto acima do máximo.
  await receive(pAtMin, 25, a.branch2.id);
  await level(pAtMin, 4, 10, a.branch2.id);

  // Com 2 em estoque e 4 a caminho passa do mínimo: não entra.
  await receive(pCovered, 2);
  await run(a.admin, (client) => invoice(client, supplierTwo, pCovered, { quantity: 4, unitPrice: 3, supplierCode: 'DOIS-COV' }));
  await level(pCovered, 5, 10);

  // Nota esquecida em conferência há 40 dias não conta como mercadoria a caminho.
  await receive(pOldInvoice, 2);
  await run(a.admin, (client) => invoice(client, supplierTwo, pOldInvoice, { quantity: 20, unitPrice: 3, supplierCode: 'DOIS-OLD', daysAgo: 40 }));
  await level(pOldInvoice, 5, 10);

  await level(pBlocked, 5, 10);
  await ownerPool.query("UPDATE product_branch_status SET status = 'blocked' WHERE product_id = $1 AND branch_id = $2", [pBlocked.id, a.branch1.id]);
});
afterAll(closePools);

describe('sugestão de compra', () => {
  it('compra até o máximo quem está no mínimo ou abaixo, contando a mercadoria a caminho e a embalagem', async () => {
    const result = await suggest();
    // Estoque 10 + 2 a caminho = 12 (abaixo de 15); faltam 18 para 30 → 2 caixas de 10 = 20, a R$ 10,50.
    expect(row(result, pLow)).toMatchObject({
      stock: 10, incoming: 2, minimum: 15, maximum: 30, needed: 18, pack: 10, packs: 2, suggested: 20,
      supplierId: supplierOneId, supplierCode: 'UM-LOW', lastCost: 10.5, total: 210, barcode: pLow.code, locked: false, surplus: [],
    });
    expect(row(result, pLow).supplierName).toBe(supplierOne.name);
    expect(row(result, pLow).lastPurchaseAt).not.toBeNull();
    // No mínimo, travado à mão, nunca comprado: sem fornecedor, embalagem de 1.
    expect(row(result, pAtMin)).toMatchObject({
      stock: 5, incoming: 0, needed: 5, pack: 1, packs: 5, suggested: 5, supplierId: null, lastCost: null, total: null, locked: true,
    });
    expect(row(result, pOldInvoice)).toMatchObject({ stock: 2, incoming: 0, needed: 8, suggested: 8 });
    expect(row(result, pOk)).toBeUndefined();
    expect(row(result, pCovered)).toBeUndefined();
    expect(row(result, pBlocked)).toBeUndefined();
    expect(result).toMatchObject({ total: 3, listed: 3, withoutSupplier: 2, estimatedTotal: 210, listedTotal: 210 });
    expect(result.suppliers).toEqual([{ id: supplierOneId, name: supplierOne.name, products: 1, total: 210 }]);
    // Por fornecedor e nome; sem fornecedor no fim.
    expect(result.products[0].id).toBe(pLow.id);
  });

  it('mostra a sobra do produto em outra filial', async () => {
    const result = await suggest();
    expect(row(result, pAtMin).surplus).toEqual([{ branchId: a.branch2.id, branchName: a.branch2.name, quantity: 15 }]);
    // Quem não vê a outra filial não vê a sobra dela.
    expect(row(await suggest(manager), pAtMin).surplus).toEqual([]);
  });

  it('filtra por fornecedor, sem fornecedor e busca', async () => {
    const one = await suggest(a.admin, { supplier: supplierOneId });
    expect(one.products.map((item) => item.id)).toEqual([pLow.id]);
    expect(one).toMatchObject({ total: 3, listed: 1, listedTotal: 210 });
    const none = await suggest(a.admin, { without: true });
    expect(none.products.map((item) => item.id).sort()).toEqual([pAtMin.id, pOldInvoice.id].sort());
    const found = await suggest(a.admin, { search: pOldInvoice.code });
    expect(found.products.map((item) => item.id)).toEqual([pOldInvoice.id]);
    expect((await suggest(a.admin, { search: 'nota antiga' })).products.map((item) => item.id)).toEqual([pOldInvoice.id]);
  });

  it('sai da sugestão quando a mercadoria chega ou o produto deixa de ter mínimo e máximo', async () => {
    await receive(pOldInvoice, 4);
    expect(row(await suggest(), pOldInvoice)).toBeUndefined();
    await ownerPool.query('UPDATE product_stock_level SET minimum = NULL, maximum = NULL, locked = false WHERE product_id = $1 AND branch_id = $2', [pAtMin.id, a.branch1.id]);
    expect(row(await suggest(), pAtMin)).toBeUndefined();
    expect(await suggest()).toMatchObject({ total: 1, withoutSupplier: 0 });
    // Filial sem nada gravado: lista vazia.
    expect(await suggest(a.admin, { branch: a.branch2.id })).toMatchObject({ total: 0, products: [], suppliers: [], estimatedTotal: 0 });
  });

  it('só quem tem a permissão na filial vê a sugestão', async () => {
    expect((await suggest(manager)).total).toBe(1);
    await expect(suggest(manager, { branch: a.branch2.id })).rejects.toSatisfy(hasCode('FA002'));
    await expect(suggest(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(suggest(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(suggest(a.admin, { branch: null })).rejects.toSatisfy(hasCode('FA002'));
    // Perfis que já lançavam nota ganharam a permissão.
    const { rows } = await ownerPool.query(
      `SELECT count(*)::int AS n FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
        WHERE rp.role_id = $1 AND p.code = 'purchases.suggest' AND rp.deleted_at IS NULL`, [a.managerRole.id]);
    expect(rows[0].n).toBe(1);
  });
});
