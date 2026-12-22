import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setUser } from './helpers.mjs';

// Vínculo ao abrir o produto e o motivo quando não vincula (0308): app.catalog_link_open.

let a;
let b;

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
const asWorker = (sql, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'catalog', true)"), sql, params);
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);

function gtin(prefix = '789') {
  let base = prefix;
  while (base.length < 12) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
async function item(barcodes, extra = {}) {
  const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
  const result = await asWorker('SELECT app.catalog_sync_apply($1::jsonb) AS r', [
    JSON.stringify([{ sourceKey, name: `Item ${sourceKey}`, barcodes, pending: false, hash: randomBytes(32).toString('hex'), images: [], ...extra }]),
  ]);
  expect(result[0].r.failures).toEqual([]);
  return (await ownerPool.query('SELECT id FROM catalog_product WHERE source_key = $1 AND deleted_at IS NULL', [sourceKey])).rows[0].id;
}
const product = (user, barcode, extra = {}) =>
  asUser(user, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Motivo ${randomInt(1e9)}`, barcode, ...extra })])
    .then((r) => r[0].id);
const linkOf = (id) => ownerPool.query('SELECT catalog_product_id FROM product WHERE id = $1', [id]).then((r) => r.rows[0].catalog_product_id);
const open = (user, productId) => asUser(user, 'SELECT app.catalog_link_open($1) AS r', [productId]).then((r) => r[0].r);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_abc12']);
});
afterAll(closePools);

describe('vínculo ao abrir o produto', () => {
  it('produto antigo com o item guardado depois: vincula ao abrir, pelo código de barras', async () => {
    const code = gtin();
    const productId = await product(a.admin, code);
    expect(await linkOf(productId)).toBeNull();
    const itemId = await item([code]);
    expect(await open(a.admin, productId)).toEqual({ reason: 'linked_now', itemId });
    expect(await linkOf(productId)).toBe(itemId);
    const events = (await ownerPool.query("SELECT source FROM product_catalog_event WHERE product_id = $1 AND kind = 'linked'", [productId])).rows;
    expect(events).toEqual([{ source: 'barcode' }]);
    expect(await open(a.admin, productId)).toEqual({ reason: 'linked' });
  });

  it('item já usado por outro produto: diz qual produto', async () => {
    const code = gtin();
    const itemId = await item([code]);
    const owner = await product(a.admin, code);
    expect(await linkOf(owner)).toBe(itemId);
    const extra = gtin();
    await ownerPool.query('INSERT INTO catalog_product_barcode (catalog_product_id, code) VALUES ($1, $2)', [itemId, extra]);
    const other = await product(a.admin, extra);
    const ownerRow = (await ownerPool.query('SELECT code, display_name FROM product WHERE id = $1', [owner])).rows[0];
    expect(await open(a.admin, other)).toEqual({
      reason: 'used', code: extra, itemId, productId: owner, productCode: Number(ownerRow.code), productName: ownerRow.display_name,
    });
    expect(await linkOf(other)).toBeNull();
  });

  it('desvinculado de propósito, ou código interno', async () => {
    const code = gtin();
    await item([code]);
    const unlinked = await product(a.admin, code);
    await ownerPool.query('UPDATE product SET catalog_product_id = NULL WHERE id = $1', [unlinked]);
    expect(await open(a.admin, unlinked)).toEqual({ reason: 'unlinked' });

    const internalCode = gtin();
    const internal = await product(a.admin, internalCode, { barcodeIsInternal: true });
    expect(await open(a.admin, internal)).toEqual({ reason: 'internal', code: internalCode });
  });

  it('nada guardado, mais de um item, pendente e fora do Catálogo', async () => {
    const missing = gtin();
    const missingProduct = await product(a.admin, missing);
    expect(await open(a.admin, missingProduct)).toEqual({ reason: 'not_stored', code: missing });

    // O mesmo número em 12 e em 13 dígitos, em dois itens: não é certo qual é.
    const twice = gtin('0789');
    const upc = twice.slice(1);
    await item([twice]);
    const secondItem = await item([gtin()]);
    await ownerPool.query('INSERT INTO catalog_product_barcode (catalog_product_id, code) VALUES ($1, $2)', [secondItem, upc]);
    const twiceProduct = await product(a.admin, twice);
    expect(await open(a.admin, twiceProduct)).toEqual({ reason: 'several', code: twice });

    const pendingCode = gtin();
    const pendingItem = await item([pendingCode], { pending: true });
    const pendingProduct = await product(a.admin, pendingCode);
    expect(await open(a.admin, pendingProduct)).toEqual({ reason: 'pending', code: pendingCode, itemId: pendingItem });

    const removedCode = gtin();
    const removedItem = await item([removedCode]);
    await ownerPool.query('UPDATE catalog_product SET external_removed_at = now() WHERE id = $1', [removedItem]);
    const removedProduct = await product(a.admin, removedCode);
    expect(await open(a.admin, removedProduct)).toEqual({ reason: 'removed', code: removedCode, itemId: removedItem });
  });

  it('cliente sem chave; outro cliente não vê nem vincula; sem permissão não abre', async () => {
    const code = gtin();
    await item([code]);
    const noKey = await product(b.admin, code);
    expect(await open(b.admin, noKey)).toEqual({ reason: 'no_key' });

    const mine = await product(a.admin, gtin());
    await expect(open(b.admin, mine)).rejects.toMatchObject({ code: 'FA006' });
    await expect(open(a.oneBranchUser, mine)).rejects.toThrow();
  });
});
