import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Controle do Catálogo por produto (C3-2): bloquear a atualização (cópia própria com a origem),
// desvincular (cópia sem origem), atualizar pelo Catálogo (no produto e em lote), voltar a seguir o
// Catálogo e a auditoria de cada ação.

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
const hash = () => Array.from({ length: 64 }, () => '0123456789abcdef'[randomInt(16)]).join('');
const VALUES = {
  cfop: '5405', cst_icms: '60', icms_rate: '', mva: '', cst_pis: '04', pis_rate: '0', cst_cofins: '04', cofins_rate: '0',
  cst_ibs_cbs: '000', c_class_trib: '000001',
};

/** Item do Catálogo com tributação no estado da filial e PMC, e um produto do grupo vinculado a ele. */
async function linked({ group = a, name = 'Item controlado' } = {}) {
  const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
  const itemHash = hash();
  await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{ sourceKey, name: `${name} ${sourceKey}`, barcodes: [gtin()], hash: itemHash, origin: '0', ncm: '30049099' }])]);
  const itemId = (await ownerPool.query('SELECT id FROM catalog_product WHERE source_key = $1 AND deleted_at IS NULL', [sourceKey])).rows[0].id;
  await asWorker('SELECT app.catalog_tax_apply($1, $2, $3, $4, $5::jsonb)', [itemId, 'SP', group.branch1.id, itemHash, JSON.stringify({ status: 'ok', values: VALUES })]);
  await ownerPool.query("INSERT INTO catalog_product_pmc (catalog_product_id, state, value) VALUES ($1, 'SP', 19.9)", [itemId]);
  const productId = (await asUser(group.admin, 'SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: `Produto ${sourceKey}`, barcode: gtin(), catalogProductId: itemId }),
  ]))[0].id;
  return { sourceKey, itemId, itemHash, productId };
}
const productItem = (productId) => ownerPool.query(
  'SELECT cp.* FROM product p JOIN catalog_product cp ON cp.id = p.catalog_product_id WHERE p.id = $1', [productId],
).then((r) => r.rows[0]);
const events = (productId) => ownerPool.query(
  'SELECT kind, source, catalog_product_id, previous_catalog_product_id FROM product_catalog_event WHERE product_id = $1 ORDER BY occurred_at, id', [productId],
).then((r) => r.rows);
const count = (table, itemId) => ownerPool.query(`SELECT count(*)::int AS n FROM ${table} WHERE catalog_product_id = $1 AND deleted_at IS NULL`, [itemId]).then((r) => r.rows[0].n);
const state = (productId, user = a.admin) => asUser(user, 'SELECT app.product_catalog_state($1) AS s', [productId]).then((r) => r[0].s);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Grupo A: SP com chave (filial 1) e sem (filial 2); RJ só sem chave. Grupo B: PR com chave.
  await ownerPool.query("UPDATE branch SET state = 'SP' WHERE id = ANY ($1)", [[a.branch1.id, a.branch2.id]]);
  await ownerPool.query("UPDATE branch SET state = 'RJ' WHERE id = $1", [a.branchFree.id]);
  await ownerPool.query("UPDATE branch SET state = 'PR' WHERE id = $1", [b.branch1.id]);
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_grupoa']);
  await asUser(b.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [b.branch1.id, randomBytes(48), 'cat_grupob']);
});
afterAll(closePools);

describe('bloquear a atualização', () => {
  it('o produto passa a usar a cópia do item de hoje (dados, tributação e PMC), fora da busca; a rotina não muda a cópia', async () => {
    const it1 = await linked();
    expect(await state(it1.productId)).toEqual({ mode: 'linked', item_id: it1.itemId, external_id: it1.sourceKey.slice(9) });
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it1.productId]);
    const copy = await productItem(it1.productId);
    expect(copy).toMatchObject({ copy_kind: 'blocked', copy_of: it1.sourceKey, copy_product_id: it1.productId, ncm: '30049099', tax_origin: 0 });
    expect(copy.id).not.toBe(it1.itemId);
    expect(copy.source_key).toMatch(/^copy:/);
    expect(await count('catalog_product_tax', copy.id)).toBe(await count('catalog_product_tax', it1.itemId));
    expect(await count('catalog_product_tax', copy.id)).toBeGreaterThan(0);
    expect(await count('catalog_product_pmc', copy.id)).toBe(1);
    expect(await state(it1.productId)).toEqual({ mode: 'blocked', item_id: copy.id, external_id: it1.sourceKey.slice(9) });
    // Só o evento da ação, sem o "trocou o vínculo".
    expect((await events(it1.productId)).map((e) => e.kind)).toEqual(['linked', 'blocked']);
    expect((await events(it1.productId)).at(-1)).toMatchObject({ source: 'manual', catalog_product_id: copy.id, previous_catalog_product_id: it1.itemId });
    // A cópia não aparece na busca.
    const found = await asUser(a.admin, 'SELECT id FROM app.search_catalog($1)', [it1.sourceKey.slice(9)]);
    expect(found.map((r) => r.id)).not.toContain(copy.id);
    const byName = await asUser(a.admin, 'SELECT id FROM app.search_catalog($1)', [`Item controlado ${it1.sourceKey}`]);
    expect(byName.map((r) => r.id)).toEqual([it1.itemId]);
    // O Catálogo mudou o item: a cópia fica como estava.
    await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{ sourceKey: it1.sourceKey, name: 'Nome novo lá', barcodes: [], hash: hash(), origin: '0' }])]);
    expect((await productItem(it1.productId)).name).toBe(`Item controlado ${it1.sourceKey}`.toUpperCase());
    // Bloqueado de novo, ou sem vínculo: FA232.
    await expect(asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it1.productId])).rejects.toSatisfy(hasCode('FA232'));
    const loose = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'Sem vínculo', barcode: gtin() })]))[0].id;
    await expect(asUser(a.admin, 'SELECT app.product_catalog_block($1)', [loose])).rejects.toSatisfy(hasCode('FA232'));
    expect(await state(loose)).toEqual({ mode: 'none', item_id: null, external_id: null });
  });

  it('a cópia de um produto não serve para outro (FA233); outro grupo e quem não cadastra produto não mexem', async () => {
    const it2 = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it2.productId]);
    const copy = await productItem(it2.productId);
    await expect(asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: 'Quer a cópia', barcode: gtin(), catalogProductId: copy.id }),
    ])).rejects.toSatisfy(hasCode('FA233'));
    const it3 = await linked();
    await expect(asUser(b.admin, 'SELECT app.product_catalog_block($1)', [it3.productId])).rejects.toSatisfy(hasCode('FA006'));
    await expect(asUser(a.oneBranchUser, 'SELECT app.product_catalog_block($1)', [it3.productId])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(b.admin, 'SELECT app.product_catalog_detach($1)', [it3.productId])).rejects.toSatisfy(hasCode('FA006'));
    expect(await asUser(b.admin, 'SELECT app.product_catalog_state($1) AS s', [it3.productId]).then((r) => r[0].s)).toBeNull();
    // Na mesma transação, o vínculo trocado depois de bloquear ainda vai para a auditoria.
    const it3b = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_block($1) AS x, app.update_product($2, $3::jsonb) AS y', [
      it3.productId, it3b.productId, JSON.stringify({ displayName: 'Trocou de item', catalogProductId: it2.itemId }),
    ]);
    expect((await events(it3b.productId)).at(-1)).toMatchObject({ kind: 'changed', catalog_product_id: it2.itemId });
    // O próprio produto pode ficar com a cópia ao salvar o cadastro.
    await asUser(a.admin, 'SELECT app.update_product($1, $2::jsonb)', [it2.productId, JSON.stringify({ displayName: 'Salvo de novo', catalogProductId: copy.id })]);
    expect((await productItem(it2.productId)).id).toBe(copy.id);
  });
});

describe('atualizar pelo Catálogo', () => {
  it('bloqueado: a cópia recebe os dados de agora; volta o item e os estados com chave para buscar a tributação', async () => {
    const it4 = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it4.productId]);
    const copy = await productItem(it4.productId);
    const newHash = hash();
    await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{ sourceKey: it4.sourceKey, name: 'Nome atualizado', barcodes: [], hash: newHash, origin: '2', ncm: '30049039', brand: 'Marca nova' }])]);
    const result = (await asUser(a.admin, 'SELECT app.product_catalog_refreshed($1, $2) AS r', [it4.productId, it4.itemId]))[0].r;
    expect(result).toEqual({ item_id: copy.id, external_id: it4.sourceKey.slice(9), tax_type: null, cities: [], targets: [{ state: 'SP', branch_id: a.branch1.id }] });
    expect(await productItem(it4.productId)).toMatchObject({ id: copy.id, name: 'NOME ATUALIZADO', ncm: '30049039', tax_origin: 2, brand: 'MARCA NOVA', external_hash: newHash, copy_kind: 'blocked' });
    expect((await events(it4.productId)).at(-1)).toMatchObject({ kind: 'refreshed', catalog_product_id: copy.id });
    // A tributação da cópia é gravada pela rotina, como a do item.
    expect(await asWorker('SELECT app.catalog_tax_apply($1, $2, $3, $4, $5::jsonb) AS s', [copy.id, 'SP', a.branch1.id, newHash, JSON.stringify({ status: 'ok', values: { ...VALUES, cfop: '5102', cst_icms: '00', icms_rate: '18' } })]).then((r) => r[0].s)).toBe('ok');
    expect((await ownerPool.query("SELECT cfop FROM catalog_product_tax WHERE catalog_product_id = $1 AND deleted_at IS NULL AND tax_regime = 3", [copy.id])).rows[0].cfop).toBe('5102');
    expect((await ownerPool.query("SELECT cfop FROM catalog_product_tax WHERE catalog_product_id = $1 AND deleted_at IS NULL AND tax_regime = 3", [it4.itemId])).rows[0].cfop).toBe('5405');
    // A chave da filial só sai para a rotina.
    expect((await asWorker('SELECT app.catalog_branch_key($1) AS k', [a.branch1.id]))[0].k).toBeInstanceOf(Buffer);
    await expect(asUser(a.admin, 'SELECT app.catalog_branch_key($1)', [a.branch1.id])).rejects.toSatisfy(hasCode('FA002'));
    // Outro item: FA232.
    const other = await linked();
    await expect(asUser(a.admin, 'SELECT app.product_catalog_refreshed($1, $2)', [it4.productId, other.itemId])).rejects.toSatisfy(hasCode('FA232'));
  });

  it('vinculado: a tributação do item é buscada de novo na próxima volta; desvinculado não atualiza', async () => {
    const it5 = await linked();
    const before = (await ownerPool.query('SELECT item_hash FROM catalog_tax_fetch WHERE catalog_product_id = $1', [it5.itemId])).rows[0].item_hash;
    expect(before).toBe(it5.itemHash);
    const result = (await asUser(a.admin, 'SELECT app.product_catalog_refreshed($1, $2) AS r', [it5.productId, it5.itemId]))[0].r;
    expect(result.item_id).toBe(it5.itemId);
    expect((await ownerPool.query('SELECT item_hash FROM catalog_tax_fetch WHERE catalog_product_id = $1', [it5.itemId])).rows[0].item_hash).toBeNull();
    const due = await asWorker('SELECT catalog_product_id FROM app.catalog_tax_due(1000)');
    expect(due.map((r) => r.catalog_product_id)).toContain(it5.itemId);
    expect((await events(it5.productId)).at(-1)).toMatchObject({ kind: 'refreshed', catalog_product_id: it5.itemId });
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [it5.productId]);
    await expect(asUser(a.admin, 'SELECT app.product_catalog_refreshed($1, $2)', [it5.productId, it5.itemId])).rejects.toSatisfy(hasCode('FA232'));
  });

  it('em lote: todos os vinculados do grupo (não os bloqueados nem de outro grupo), com o registro em cada um', async () => {
    const [x, y, blocked] = [await linked(), await linked(), await linked()];
    const otherGroup = await linked({ group: b });
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [blocked.productId]);
    // A cópia bloqueada já recebeu a tributação dela uma vez: o lote não mexe.
    const blockedCopy = await productItem(blocked.productId);
    await asWorker('SELECT app.catalog_tax_apply($1, $2, $3, $4, $5::jsonb)', [blockedCopy.id, 'SP', a.branch1.id, blocked.itemHash, JSON.stringify({ status: 'ok', values: VALUES })]);
    const total =(await asUser(a.admin, 'SELECT app.catalog_refresh_linked() AS n'))[0].n;
    expect(total).toBeGreaterThanOrEqual(2);
    for (const item of [x, y]) {
      expect((await events(item.productId)).at(-1)).toMatchObject({ kind: 'refreshed', source: 'manual' });
      expect((await ownerPool.query('SELECT item_hash FROM catalog_tax_fetch WHERE catalog_product_id = $1', [item.itemId])).rows[0].item_hash).toBeNull();
    }
    expect((await events(blocked.productId)).at(-1).kind).toBe('blocked');
    expect((await ownerPool.query('SELECT item_hash FROM catalog_tax_fetch WHERE catalog_product_id = $1', [blockedCopy.id])).rows[0].item_hash).toBe(blocked.itemHash);
    expect((await events(otherGroup.productId)).at(-1).kind).toBe('linked');
    expect((await ownerPool.query('SELECT item_hash FROM catalog_tax_fetch WHERE catalog_product_id = $1', [otherGroup.itemId])).rows[0].item_hash).toBe(otherGroup.itemHash);
    await expect(asUser(a.oneBranchUser, 'SELECT app.catalog_refresh_linked()')).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('voltar a seguir e desvincular', () => {
  it('voltar a seguir: o produto volta ao item e a cópia sai; só do bloqueado e com o item de origem', async () => {
    const it6 = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it6.productId]);
    const copy = await productItem(it6.productId);
    const other = await linked();
    await expect(asUser(a.admin, 'SELECT app.product_catalog_unblock($1, $2)', [it6.productId, other.itemId])).rejects.toSatisfy(hasCode('FA232'));
    await asUser(a.admin, 'SELECT app.product_catalog_unblock($1, $2)', [it6.productId, it6.itemId]);
    expect((await productItem(it6.productId)).id).toBe(it6.itemId);
    expect((await ownerPool.query('SELECT deleted_at FROM catalog_product WHERE id = $1', [copy.id])).rows[0].deleted_at).not.toBeNull();
    expect((await events(it6.productId)).map((e) => e.kind)).toEqual(['linked', 'blocked', 'unblocked']);
    expect((await events(it6.productId)).at(-1)).toMatchObject({ catalog_product_id: it6.itemId, previous_catalog_product_id: copy.id });
    await expect(asUser(a.admin, 'SELECT app.product_catalog_unblock($1, $2)', [it6.productId, it6.itemId])).rejects.toSatisfy(hasCode('FA232'));
  });

  it('desvincular: do vinculado vira cópia sem origem; do bloqueado, a cópia perde a origem; de novo, FA232', async () => {
    const it7 = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [it7.productId]);
    const own = await productItem(it7.productId);
    expect(own).toMatchObject({ copy_kind: 'detached', copy_of: null, copy_product_id: it7.productId });
    expect(await count('catalog_product_tax', own.id)).toBeGreaterThan(0);
    expect(await state(it7.productId)).toEqual({ mode: 'detached', item_id: own.id, external_id: null });
    expect((await events(it7.productId)).map((e) => e.kind)).toEqual(['linked', 'detached']);
    await expect(asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [it7.productId])).rejects.toSatisfy(hasCode('FA232'));
    await expect(asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it7.productId])).rejects.toSatisfy(hasCode('FA232'));

    const it8 = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it8.productId]);
    const copy = await productItem(it8.productId);
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [it8.productId]);
    expect(await productItem(it8.productId)).toMatchObject({ id: copy.id, copy_kind: 'detached', copy_of: null });
    expect((await events(it8.productId)).map((e) => e.kind)).toEqual(['linked', 'blocked', 'detached']);
    // Item próprio (fora do Catálogo externo) não desvincula.
    const ownItem = (await ownerPool.query("INSERT INTO catalog_product (source_key, name) VALUES ($1, 'Item próprio') RETURNING id", [`manual:${randomInt(1e9)}`])).rows[0].id;
    const ownProduct = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'Com item próprio', barcode: gtin(), catalogProductId: ownItem })]))[0].id;
    expect((await state(ownProduct)).mode).toBe('own');
    await expect(asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [ownProduct])).rejects.toSatisfy(hasCode('FA232'));
  });

  it('a cobertura da tributação não conta a cópia como esperando a busca do Catálogo', async () => {
    const it9 = await linked();
    await ownerPool.query(
      "INSERT INTO product_branch_status (economic_group_id, product_id, branch_id, status) VALUES ($1, $2, $3, 'active') ON CONFLICT DO NOTHING",
      [a.group.id, it9.productId, a.branch1.id],
    ).catch(() => undefined);
    const waiting = async () => Number((await asUser(a.admin, 'SELECT * FROM app.tax_coverage()')).find((r) => r.branch_id === a.branch1.id).catalog_waiting);
    const before = await waiting();
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [it9.productId]);
    expect(await waiting()).toBe(before);
  });

  it('a auditoria do produto mostra as ações com os nomes', async () => {
    const it10 = await linked({ name: 'Auditado' });
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [it10.productId]);
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [it10.productId]);
    const history = await asUser(a.admin, 'SELECT kind, catalog_name, user_name FROM app.product_catalog_history($1)', [it10.productId]);
    expect(history.map((h) => h.kind)).toEqual(['detached', 'blocked', 'linked']);
    expect(history[0].catalog_name).toContain('AUDITADO');
    expect(history[0].user_name).toBeTruthy();
  });
});

describe('vincular de novo depois de desvincular', () => {
  it('o desvinculado volta ao item do Catálogo pelo cadastro, com auditoria, e segue o Catálogo de novo', async () => {
    const item = await linked();
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [item.productId]);
    const copy = await productItem(item.productId);
    expect((await state(item.productId)).mode).toBe('detached');
    // O item ficou livre: a busca não o mostra como usado por outro produto.
    const found = await asUser(a.admin, 'SELECT id, product_id FROM app.search_catalog($1)', [`Item controlado ${item.sourceKey}`]);
    expect(found).toEqual([{ id: item.itemId, product_id: null }]);
    await asUser(a.admin, 'SELECT app.update_product($1, $2::jsonb)', [
      item.productId, JSON.stringify({ displayName: 'Voltou ao Catálogo', catalogProductId: item.itemId, catalogSource: 'manual' }),
    ]);
    expect(await state(item.productId)).toEqual({ mode: 'linked', item_id: item.itemId, external_id: item.sourceKey.slice(9) });
    expect((await events(item.productId)).at(-1)).toMatchObject({
      kind: 'changed', source: 'manual', catalog_product_id: item.itemId, previous_catalog_product_id: copy.id,
    });
    // E pode ser bloqueado ou desvinculado outra vez.
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [item.productId]);
    expect((await state(item.productId)).mode).toBe('detached');
  });
});
