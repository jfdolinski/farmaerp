import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Refazer vínculos com o Catálogo (0308): a plataforma tira todos os vínculos de um cliente e vincula
// de novo pela regra de hoje (código principal), com os itens já guardados aqui.

let a;
let b;
let platform;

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
  asUser(user, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Refaz ${randomInt(1e9)}`, barcode, ...extra })])
    .then((r) => r[0].id);
const linkOf = (id) => ownerPool.query('SELECT catalog_product_id FROM product WHERE id = $1', [id]).then((r) => r.rows[0].catalog_product_id);
const setLink = (id, itemId) => ownerPool.query('UPDATE product SET catalog_product_id = $2 WHERE id = $1', [id, itemId]);
const relink = (group) => asUser(platform, 'SELECT app.catalog_relink($1) AS r', [group.group.id]).then((r) => r[0].r);
const events = (id) =>
  ownerPool.query('SELECT kind, source FROM product_catalog_event WHERE product_id = $1 ORDER BY occurred_at, id', [id]).then((r) => r.rows);
const codeOf = (id) => ownerPool.query('SELECT code FROM product WHERE id = $1', [id]).then((r) => BigInt(r.rows[0].code));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_abc12']);
  const [{ id }] = (await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma refaz') RETURNING id", [a.group.id])).rows;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [id]);
  platform = { id };
});
afterAll(closePools);

describe('refazer vínculos com o Catálogo', () => {
  it('só o administrador da plataforma; cliente que não existe é recusado', async () => {
    await expect(asUser(a.admin, 'SELECT app.catalog_relink($1)', [a.group.id])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT * FROM app.catalog_relink_groups()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT * FROM app.catalog_relink_runs()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(platform, 'SELECT app.catalog_relink($1)', ['00000000-0000-7000-8000-000000000000'])).rejects.toSatisfy(hasCode('FA006'));
    const groups = await asUser(platform, 'SELECT * FROM app.catalog_relink_groups()');
    expect(groups.map((g) => g.group_id)).toEqual(expect.arrayContaining([a.group.id, b.group.id]));
  });

  it('vínculo à mão por outro item e cópia própria: perdem o vínculo e voltam pelo principal', async () => {
    const [manualCode, blockedCode] = [gtin(), gtin()];
    const manualItem = await item([manualCode]);
    const otherItem = await item([gtin()]);
    const manual = await product(a.admin, manualCode);
    // Vinculado à mão a outro item (não o do código principal).
    await setLink(manual, otherItem);
    const blockedItem = await item([blockedCode]);
    const blocked = await product(a.admin, blockedCode);
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [blocked]);
    const copy = await linkOf(blocked);
    expect(copy).not.toBe(blockedItem);

    const result = await relink(a);
    expect(result).toMatchObject({ groupId: a.group.id, hasKey: true });
    expect(result.unlinked).toBeGreaterThanOrEqual(2);
    expect(await linkOf(manual)).toBe(manualItem);
    expect(await linkOf(blocked)).toBe(blockedItem);
    // A cópia própria só perdeu o vínculo: continua guardada.
    const kept = (await ownerPool.query('SELECT copy_kind, deleted_at FROM catalog_product WHERE id = $1', [copy])).rows[0];
    expect(kept).toEqual({ copy_kind: 'blocked', deleted_at: null });
    expect((await events(manual)).slice(-2)).toEqual([{ kind: 'reset', source: 'manual' }, { kind: 'linked', source: 'barcode' }]);
  });

  it('produto com fabricante próprio volta a vincular; quem não volta fica com o fabricante do Catálogo', async () => {
    const maker = (id) => ownerPool.query('SELECT own_manufacturer FROM product WHERE id = $1', [id]).then((r) => r.rows[0].own_manufacturer);
    // Sem item no Catálogo na hora do cadastro: guarda o fabricante próprio.
    const code = gtin();
    const own = await product(a.admin, code, { ownManufacturer: 'CIMED' });
    expect(await maker(own)).toBe('CIMED');
    const itemId = await item([code]);
    // Vinculado à mão a um item com outro código: não volta.
    const otherItem = await item([gtin()], { manufacturer: 'ANASOL REFAZ' });
    const lost = await product(a.admin, gtin());
    await setLink(lost, otherItem);

    await relink(a);
    expect([await linkOf(own), await maker(own)]).toEqual([itemId, null]);
    expect([await linkOf(lost), await maker(lost)]).toEqual([null, 'ANASOL REFAZ']);
  });

  it('um produto que o banco recusa fica sem Catálogo e não derruba os outros', async () => {
    const [badCode, goodCode] = [gtin(), gtin()];
    const bad = await product(a.admin, badCode);
    const good = await product(a.admin, goodCode);
    // Grupo de comissão que não existe mais neste cliente (dado antigo): a tabela recusa mexer no produto.
    const foreign = (await ownerPool.query(
      "INSERT INTO product_group (economic_group_id, kind, name) VALUES ($1, 'commission', $2) RETURNING id", [b.group.id, `G ${randomInt(1e9)}`])).rows[0].id;
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query('ALTER TABLE product DISABLE TRIGGER validate_parent');
      await client.query('UPDATE product SET commission_group_id = $2 WHERE id = $1', [bad, foreign]);
      await client.query('SET CONSTRAINTS ALL IMMEDIATE');
      await client.query('ALTER TABLE product ENABLE TRIGGER validate_parent');
      await client.query('COMMIT');
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
    await item([badCode]);
    const goodItem = await item([goodCode]);
    await relink(a);
    expect([await linkOf(bad), await linkOf(good)]).toEqual([null, goodItem]);
  });

  it('desvínculo de propósito anterior deixa de segurar (na hora e na rotina do dia)', async () => {
    const code = gtin();
    const itemId = await item([code]);
    const productId = await product(a.admin, code);
    expect(await linkOf(productId)).toBe(itemId);
    await setLink(productId, null);
    expect((await events(productId)).at(-1)).toMatchObject({ kind: 'unlinked' });
    const pending = async () =>
      (await ownerPool.query('SELECT 1 FROM app.catalog_link_pending() WHERE product_id = $1', [productId])).rowCount;
    expect(await pending()).toBe(0);
    const open = () => asUser(a.admin, 'SELECT app.catalog_link_open($1) AS r', [productId]).then((r) => r[0].r.reason);
    expect(await open()).toBe('unlinked');
    await relink(a);
    expect(await linkOf(productId)).toBe(itemId);
    // Depois do recomeço, um novo desvínculo de propósito volta a segurar.
    await setLink(productId, null);
    expect(await pending()).toBe(0);
    expect((await ownerPool.query('SELECT app.catalog_link_allowed($1) AS ok', [productId])).rows[0].ok).toBe(false);
  });

  it('dois produtos com o mesmo item: fica com o de menor código; só código secundário fica sem vínculo', async () => {
    // Um item com dois códigos; cada produto tem um deles como principal.
    const [codeA, codeB] = [gtin(), gtin()];
    const sharedItem = await item([codeA, codeB]);
    const first = await product(a.admin, codeA);
    const second = await product(a.admin, codeB);
    const secondaryCode = gtin();
    const secondaryItem = await item([secondaryCode]);
    const secondaryOnly = await product(a.admin, gtin());
    await asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [secondaryOnly, JSON.stringify({ code: secondaryCode })]);
    await setLink(secondaryOnly, secondaryItem);

    await relink(a);
    const [winner, loser] = (await codeOf(first)) < (await codeOf(second)) ? [first, second] : [second, first];
    expect(await linkOf(winner)).toBe(sharedItem);
    expect(await linkOf(loser)).toBeNull();
    expect(await linkOf(secondaryOnly)).toBeNull();
  });

  it('um cliente não mexe no outro; cliente sem chave só desvincula; tudo fica registrado', async () => {
    const code = gtin();
    const itemId = await item([code]);
    const inA = await product(a.admin, code);
    expect(await linkOf(inA)).toBe(itemId);
    const inB = await product(b.admin, gtin());
    await setLink(inB, itemId);

    const result = await relink(b);
    expect(result).toMatchObject({ groupId: b.group.id, hasKey: false, relinked: 0 });
    expect(result.unlinked).toBeGreaterThanOrEqual(1);
    expect(await linkOf(inB)).toBeNull();
    expect(await linkOf(inA)).toBe(itemId);
    const runs = await asUser(platform, 'SELECT * FROM app.catalog_relink_runs(5)');
    expect(runs[0]).toMatchObject({ group_name: b.group.name, user_name: 'PLATAFORMA REFAZ', relinked: 0 });
    expect(runs[0].without_catalog).toBeGreaterThanOrEqual(1);
  });
});
