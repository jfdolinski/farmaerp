import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Vínculo automático com o Catálogo: a atualização vincula os produtos sem Catálogo de todos os
// clientes pelo código de barras principal; o resto fica para a mão.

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
const asWorker = (sql, params, worker = 'catalog') =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), sql, params);
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const setKey = (user, branch) => asUser(user, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [branch.id, randomBytes(48), 'cat_abc12']);

/** GTIN-13 com dígito certo, ao acaso. */
function gtin() {
  let base = '789';
  for (let i = 0; i < 9; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
/** Item guardado do Catálogo com os códigos dados. */
async function item(barcodes, extra = {}) {
  const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
  const result = await asWorker('SELECT app.catalog_sync_apply($1::jsonb) AS r', [
    JSON.stringify([{ sourceKey, name: `Item ${sourceKey}`, barcodes, pending: false, hash: randomBytes(32).toString('hex'), images: [], ...extra }]),
  ]);
  expect(result[0].r.failures).toEqual([]);
  return (await ownerPool.query('SELECT id FROM catalog_product WHERE source_key = $1 AND deleted_at IS NULL', [sourceKey])).rows[0].id;
}
/** Produto sem Catálogo, com o código principal dado. */
const product = (user, barcode, extra = {}) =>
  asUser(user, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Sem Catálogo ${randomInt(1e9)}`, barcode, ...extra })])
    .then((r) => r[0].id);
const linkOf = (id) => ownerPool.query('SELECT catalog_product_id FROM product WHERE id = $1', [id]).then((r) => r.rows[0].catalog_product_id);
/** Uma rodada: começa, vincula e termina. Devolve quantos vinculou. */
async function round() {
  const started = (await asWorker('SELECT app.catalog_sync_start($1, $2) AS s', ['manual', a.branch1.id]))[0].s;
  const linked = (await asWorker('SELECT app.catalog_auto_link($1) AS n', [started.runId]))[0].n;
  await asWorker('SELECT app.catalog_sync_finish($1, $2::jsonb, NULL)', [started.runId, JSON.stringify({ status: 'unchanged', items: 0, changed: 0, failed: 0 })]);
  return { linked, runId: started.runId };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await setKey(a.admin, a.branch1);
});
afterAll(closePools);

describe('vínculo automático com o Catálogo', () => {
  it('vincula pelo código de barras principal, registra como automático e conta na rodada', async () => {
    // Produto cadastrado antes de o item chegar aqui (com o item já guardado, o vínculo é na hora: 0307).
    const code = gtin();
    const productId = await product(a.admin, code);
    const itemId = await item([code]);
    expect(await asWorker('SELECT * FROM app.catalog_link_codes()')).toContainEqual({ code, fresh: true });
    const { linked, runId } = await round();
    expect(linked).toBeGreaterThanOrEqual(1);
    expect(await linkOf(productId)).toBe(itemId);
    const events = (await ownerPool.query("SELECT kind, source, user_id FROM product_catalog_event WHERE product_id = $1 AND kind = 'linked'", [productId])).rows;
    expect(events).toEqual([{ kind: 'linked', source: 'barcode', user_id: null }]);
    expect((await ownerPool.query('SELECT linked FROM catalog_sync_run WHERE id = $1', [runId])).rows[0].linked).toBe(linked);
    // Já vinculado: a próxima rodada não mexe.
    expect((await round()).linked).toBe(0);
  });

  it('os outros códigos de barras do produto não contam', async () => {
    const [main, second] = [gtin(), gtin()];
    await item([second]);
    const productId = await product(a.admin, main);
    await ownerPool.query('INSERT INTO product_barcode (economic_group_id, product_id, code) VALUES ($1, $2, $3)', [a.group.id, productId, second]);
    expect((await asWorker('SELECT * FROM app.catalog_link_codes()')).map((r) => r.code)).not.toContain(second);
    await round();
    expect(await linkOf(productId)).toBeNull();
  });

  it('código do Catálogo com menos dígitos casa com o principal de 13', async () => {
    // EAN-8 com o dígito certo.
    const short = '78912342';
    const padded = short.padStart(13, '0');
    await ownerPool.query('UPDATE catalog_product_barcode SET deleted_at = now() WHERE code = $1 AND deleted_at IS NULL', [short]);
    await ownerPool.query('UPDATE product_barcode SET deleted_at = now() WHERE code = $1 AND deleted_at IS NULL', [padded]);
    const itemId = await ownerPool.query(
      "INSERT INTO catalog_product (source_key, name) VALUES ($1, 'Item curto') RETURNING id", [`catalogo:${randomInt(1, 999_999_999)}`],
    ).then((r) => r.rows[0].id);
    await ownerPool.query('INSERT INTO catalog_product_barcode (catalog_product_id, code) VALUES ($1, $2)', [itemId, short]);
    const productId = await product(a.admin, padded);
    await round();
    expect(await linkOf(productId)).toBe(itemId);
  });

  it('cliente sem chave do Catálogo fica de fora; com a chave, entra', async () => {
    const code = gtin();
    const itemId = await item([code]);
    const productId = await product(b.admin, code);
    await round();
    expect(await linkOf(productId)).toBeNull();
    await setKey(b.admin, b.branch1);
    await round();
    expect(await linkOf(productId)).toBe(itemId);
  });

  it('produto desvinculado de propósito, código interno e item pendente ou fora do Catálogo ficam para a mão', async () => {
    // Desvinculado: vinculou, alguém tirou o vínculo, a rodada não devolve.
    const code = gtin();
    const itemId = await item([code]);
    const unlinked = await product(a.admin, code, { catalogProductId: itemId });
    await ownerPool.query('UPDATE product SET catalog_product_id = NULL WHERE id = $1', [unlinked]);
    expect((await ownerPool.query("SELECT count(*)::int AS n FROM product_catalog_event WHERE product_id = $1 AND kind = 'unlinked'", [unlinked])).rows[0].n).toBe(1);
    // Item pendente e item que saiu do Catálogo.
    const [pendingCode, goneCode] = [gtin(), gtin()];
    await item([pendingCode], { pending: true });
    const goneItem = await item([goneCode]);
    await ownerPool.query('UPDATE catalog_product SET external_removed_at = now() WHERE id = $1', [goneItem]);
    const pending = await product(a.admin, pendingCode);
    const gone = await product(a.admin, goneCode);
    // Código interno da loja.
    const internalCode = gtin();
    await item([internalCode]);
    const internal = await product(a.admin, internalCode, { barcodeIsInternal: true });
    await round();
    for (const id of [unlinked, pending, gone, internal]) expect(await linkOf(id), id).toBeNull();
  });

  it('item já usado por outro produto do cliente não é vinculado de novo', async () => {
    const [first, second] = [gtin(), gtin()];
    const itemId = await item([first]);
    const used = await product(a.admin, first, { catalogProductId: itemId });
    // O Catálogo ganha mais um código no mesmo item, que é o principal de outro produto do cliente.
    await ownerPool.query('INSERT INTO catalog_product_barcode (catalog_product_id, code) VALUES ($1, $2)', [itemId, second]);
    const other = await product(a.admin, second);
    await round();
    expect(await linkOf(used)).toBe(itemId);
    expect(await linkOf(other)).toBeNull();
  });

  it('produto que já passou por uma rodada não pede a lista de novo; mexeu nele, pede', async () => {
    const code = gtin();
    const productId = await product(a.admin, code);
    const mine = async () => (await asWorker('SELECT * FROM app.catalog_link_codes()')).find((r) => r.code === code);
    expect(await mine()).toEqual({ code, fresh: true });
    await round();
    expect(await mine()).toEqual({ code, fresh: false });
    await ownerPool.query("UPDATE product SET display_name = display_name || ' X' WHERE id = $1", [productId]);
    expect(await mine()).toEqual({ code, fresh: true });
  });

  it('só a rotina do Catálogo vincula', async () => {
    for (const sql of ['SELECT * FROM app.catalog_link_codes()', 'SELECT app.catalog_auto_link(gen_random_uuid())']) {
      await expect(asUser(a.admin, sql), sql).rejects.toSatisfy(hasCode('FA002'));
      await expect(asWorker(sql, [], 'fiscal'), sql).rejects.toSatisfy(hasCode('FA002'));
    }
    await expect(asUser(a.admin, 'SELECT * FROM app.catalog_link_pending()')).rejects.toThrow();
  });
});
