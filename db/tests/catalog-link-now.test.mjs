import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setUser } from './helpers.mjs';

// Vínculo com o Catálogo na hora (0307): o produto é ligado assim que ganha o código de barras
// principal, com as regras da rotina diária e só com os itens já guardados aqui (sem chamar o Catálogo).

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

function gtin() {
  let base = '789';
  for (let i = 0; i < 9; i += 1) base += String(randomInt(10));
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
  asUser(user, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Agora ${randomInt(1e9)}`, barcode, ...extra })])
    .then((r) => r[0].id);
const linkOf = (id) => ownerPool.query('SELECT catalog_product_id FROM product WHERE id = $1', [id]).then((r) => r.rows[0].catalog_product_id);
const addBarcode = (user, productId, code, extra = {}) =>
  asUser(user, 'SELECT app.add_barcode($1, $2::jsonb) AS id', [productId, JSON.stringify({ code, ...extra })]).then((r) => r[0].id);
const setPrimary = (user, barcodeId) => asUser(user, 'SELECT app.set_primary_barcode($1)', [barcodeId]);
const linkCode = (user, productId) => asUser(user, 'SELECT app.catalog_link_code($1) AS code', [productId]).then((r) => r[0].code);
const linkProduct = (user, productId) => asUser(user, 'SELECT app.catalog_link_product($1) AS ok', [productId]).then((r) => r[0].ok);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_abc12']);
});
afterAll(closePools);

describe('vínculo com o Catálogo na hora', () => {
  it('cadastro com o principal já guardado: vincula na hora, pelo código de barras', async () => {
    const code = gtin();
    const itemId = await item([code]);
    const productId = await product(a.admin, code);
    expect(await linkOf(productId)).toBe(itemId);
    const events = (await ownerPool.query('SELECT kind, source FROM product_catalog_event WHERE product_id = $1', [productId])).rows;
    expect(events).toEqual([{ kind: 'linked', source: 'barcode' }]);
  });

  it('clone com o código principal guardado vincula na hora', async () => {
    const code = gtin();
    const itemId = await item([code]);
    const source = await product(a.admin, gtin());
    const cloned = (await asUser(a.admin, 'SELECT app.clone_product($1, $2::jsonb) AS r', [source, JSON.stringify({ displayName: 'Clone agora', barcode: code })]))[0].r;
    expect(await linkOf(cloned.id)).toBe(itemId);
  });

  it('só um código que não é o principal: não vincula; virou principal, vincula', async () => {
    const second = gtin();
    const itemId = await item([second]);
    const productId = await product(a.admin, gtin());
    const barcodeId = await addBarcode(a.admin, productId, second);
    expect(await linkOf(productId)).toBeNull();
    await setPrimary(a.admin, barcodeId);
    expect(await linkOf(productId)).toBe(itemId);
  });

  it('desvinculado de propósito: trocar o principal não vincula de novo', async () => {
    const [first, second] = [gtin(), gtin()];
    const firstItem = await item([first]);
    await item([second]);
    const productId = await product(a.admin, first);
    expect(await linkOf(productId)).toBe(firstItem);
    await ownerPool.query('UPDATE product SET catalog_product_id = NULL WHERE id = $1', [productId]);
    const barcodeId = await addBarcode(a.admin, productId, second);
    await setPrimary(a.admin, barcodeId);
    expect(await linkOf(productId)).toBeNull();
    expect(await linkCode(a.admin, productId)).toBeNull();
  });

  it('item já usado por outro produto, código interno ou item pendente: fica sem vínculo', async () => {
    const used = gtin();
    const usedItem = await item([used]);
    const owner = await product(a.admin, used);
    expect(await linkOf(owner)).toBe(usedItem);
    const extra = gtin();
    await ownerPool.query('INSERT INTO catalog_product_barcode (catalog_product_id, code) VALUES ($1, $2)', [usedItem, extra]);
    const other = await product(a.admin, extra);

    const internalCode = gtin();
    await item([internalCode]);
    const internal = await product(a.admin, internalCode, { barcodeIsInternal: true });

    const pendingCode = gtin();
    await item([pendingCode], { pending: true });
    const pending = await product(a.admin, pendingCode);

    for (const [name, id] of Object.entries({ other, internal, pending })) expect(await linkOf(id), name).toBeNull();
  });

  it('cliente sem chave do Catálogo não vincula na hora', async () => {
    const code = gtin();
    await item([code]);
    const productId = await product(b.admin, code);
    expect(await linkOf(productId)).toBeNull();
    expect(await linkCode(b.admin, productId)).toBeNull();
  });

  it('a API consulta só o principal e vincula depois de o item ser guardado', async () => {
    const [main, second] = [gtin(), gtin()];
    const productId = await product(a.admin, main);
    await addBarcode(a.admin, productId, second);
    expect(await linkCode(a.admin, productId)).toBe(main);
    // Outro cliente não vê o código nem vincula o produto.
    expect(await linkCode(b.admin, productId)).toBeNull();
    expect(await linkProduct(b.admin, productId)).toBe(false);
    // Sem o item guardado (Catálogo fora do ar): nada acontece e nada falha.
    expect(await linkProduct(a.admin, productId)).toBe(false);
    const itemId = await item([main]);
    expect(await linkProduct(a.admin, productId)).toBe(true);
    expect(await linkOf(productId)).toBe(itemId);
    expect(await linkCode(a.admin, productId)).toBeNull();
  });

  it('produto com fabricante próprio também vincula: na hora e na rotina do dia', async () => {
    const maker = (id) => ownerPool.query('SELECT own_manufacturer FROM product WHERE id = $1', [id]).then((r) => r.rows[0].own_manufacturer);
    const [now, daily] = [gtin(), gtin()];
    const first = await product(a.admin, now, { ownManufacturer: 'CIMED' });
    const second = await product(a.admin, daily, { ownManufacturer: 'ANASOL' });
    const firstItem = await item([now]);
    const secondItem = await item([daily]);
    expect(await linkProduct(a.admin, first)).toBe(true);
    await asWorker('SELECT app.catalog_auto_link(NULL)', []);
    expect([await linkOf(first), await maker(first)]).toEqual([firstItem, null]);
    expect([await linkOf(second), await maker(second)]).toEqual([secondItem, null]);
  });
});
