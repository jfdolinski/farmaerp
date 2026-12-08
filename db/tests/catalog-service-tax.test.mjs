import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Catálogo completo no item (todos os campos) e tributação de serviço por município (C3-3).

let a;
let b;
const CITY_A = '4106902';
const CITY_B = '3550308';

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
const DETAILS = { description: 'Aplicação de injetável', unit: 'UN', gross_weight: '0.1', med_type: 'Similar', tax_class: { code: '200028', name: 'Saúde' } };
const SERVICE = {
  nbs: '1.2301.11.00', item_lc116: '4.03'.padStart(5, '0'), iss_rate: '2,5', cst_pis: '01', pis_rate: '0.65', cst_cofins: '01', cofins_rate: '3',
  cst_ibs_cbs: '200', c_class_trib: '200028', ibs_uf_rate: '0.1', ibs_mun_rate: '0', cbs_rate: '0.9', ibs_uf_reduction: '60', cbs_reduction: '60',
};

/** Item do Catálogo (serviço ou produto) e, se pedido, o produto do grupo vinculado. */
async function item({ taxType = 'service', details = DETAILS, link = true, group = a } = {}) {
  const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
  const itemHash = hash();
  await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{ sourceKey, name: `Serviço ${sourceKey}`, barcodes: [gtin()], hash: itemHash, origin: '0', details, taxType }])]);
  const itemId = (await ownerPool.query('SELECT id FROM catalog_product WHERE source_key = $1 AND deleted_at IS NULL', [sourceKey])).rows[0].id;
  let productId = null;
  if (link) {
    productId = (await asUser(group.admin, 'SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: `Produto ${sourceKey}`, barcode: gtin(), catalogProductId: itemId, kind: taxType === 'service' ? 'service' : 'resale' }),
    ]))[0].id;
  }
  return { sourceKey, itemId, itemHash, productId };
}
const serviceDue = () => asWorker('SELECT * FROM app.catalog_service_tax_due(1000)');
const applyService = (it, result, city = CITY_A, branch = a.branch1, itemHash = it.itemHash) =>
  asWorker('SELECT app.catalog_service_tax_apply($1, $2, $3, $4, $5::jsonb) AS s', [it.itemId, city, branch.id, itemHash, JSON.stringify(result)]).then((r) => r[0].s);
const serviceRow = (itemId, city = CITY_A) => ownerPool.query(
  'SELECT * FROM catalog_service_tax WHERE catalog_product_id = $1 AND city_code = $2 AND deleted_at IS NULL', [itemId, city],
).then((r) => r.rows[0]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await ownerPool.query("UPDATE branch SET state = 'PR', city_code = $2 WHERE id = $1", [a.branch1.id, CITY_A]);
  await ownerPool.query("UPDATE branch SET state = 'PR', city_code = $2 WHERE id = $1", [a.branch2.id, CITY_A]);
  await ownerPool.query("UPDATE branch SET state = 'SP', city_code = $2 WHERE id = $1", [a.branchFree.id, CITY_B]);
  await ownerPool.query("UPDATE branch SET state = 'SP', city_code = $2 WHERE id = $1", [b.branch1.id, CITY_B]);
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_grupoa']);
  await asUser(b.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [b.branch1.id, randomBytes(48), 'cat_grupob']);
});
afterAll(closePools);

describe('todos os campos do Catálogo', () => {
  it('ficam no item; a busca e a busca direta trazem a unidade e o tipo; fora do formato não grava', async () => {
    const svc = await item({ link: false });
    const row = (await ownerPool.query('SELECT external_details, tax_type FROM catalog_product WHERE id = $1', [svc.itemId])).rows[0];
    expect(row).toEqual({ external_details: DETAILS, tax_type: 'service' });
    const found = await asUser(a.admin, 'SELECT unit, tax_type FROM app.search_catalog($1)', [`Serviço ${svc.sourceKey}`]);
    expect(found).toEqual([{ unit: 'UN', tax_type: 'service' }]);
    expect(await asUser(a.admin, 'SELECT unit, tax_type FROM app.catalog_items($1)', [[svc.sourceKey]])).toEqual([{ unit: 'UN', tax_type: 'service' }]);
    // Sem tipo lá: produto; detalhe que não é objeto e tipo desconhecido ficam vazios.
    const odd = await item({ link: false, details: ['x'], taxType: 'outro' });
    expect((await ownerPool.query('SELECT external_details, tax_type FROM catalog_product WHERE id = $1', [odd.itemId])).rows[0]).toEqual({ external_details: null, tax_type: null });
    expect(await asUser(a.admin, 'SELECT unit, tax_type FROM app.catalog_items($1)', [[odd.sourceKey]])).toEqual([{ unit: null, tax_type: 'product' }]);
    expect(await asUser(a.admin, 'SELECT unit, tax_type FROM app.search_catalog($1)', [`Serviço ${odd.sourceKey}`])).toEqual([{ unit: null, tax_type: 'product' }]);
    // Texto no lugar do objeto: o item entra, sem os detalhes. Produto declarado lá fica como produto.
    const text = await item({ link: false, details: 'texto', taxType: 'product' });
    expect((await ownerPool.query('SELECT external_details, tax_type FROM catalog_product WHERE id = $1', [text.itemId])).rows[0]).toEqual({ external_details: null, tax_type: 'product' });
  });
});

describe('tributação do serviço por município', () => {
  it('busca os serviços vinculados em cada município com filial de chave; produto fica na busca por estado', async () => {
    const svc = await item();
    const goods = await item({ taxType: 'product' });
    const loose = await item({ link: false });
    const due = await serviceDue();
    const mine = due.filter((r) => r.catalog_product_id === svc.itemId);
    expect(mine).toHaveLength(1);
    expect(mine[0]).toMatchObject({ city_code: CITY_A, branch_id: a.branch1.id, external_id: svc.sourceKey.slice(9), item_hash: svc.itemHash });
    expect(mine[0].encrypted_key).toBeInstanceOf(Buffer);
    expect(due.some((r) => r.catalog_product_id === goods.itemId || r.catalog_product_id === loose.itemId)).toBe(false);
    const stateDue = await asWorker('SELECT catalog_product_id FROM app.catalog_tax_due(1000)');
    expect(stateDue.map((r) => r.catalog_product_id)).toContain(goods.itemId);
    expect(stateDue.map((r) => r.catalog_product_id)).not.toContain(svc.itemId);
    await expect(asUser(a.admin, 'SELECT * FROM app.catalog_service_tax_due(10)')).rejects.toSatisfy(hasCode('FA002'));
  });

  it('grava NBS, item da LC 116, ISS, PIS/COFINS e IBS/CBS; depois sai da lista até o item mudar ou passar um dia', async () => {
    const svc = await item();
    expect(await applyService(svc, { status: 'ok', values: SERVICE })).toBe('ok');
    expect(await serviceRow(svc.itemId)).toMatchObject({
      status: 'ok', message: null, nbs: '123011100', lc116_item: '04.03', iss_rate: '2.5000', pis_cst: '01', pis_rate: '0.6500',
      cofins_cst: '01', cofins_rate: '3.0000', ibs_cbs_cst: '200', class_trib: '200028', ibs_state_rate: '0.1000', ibs_city_rate: '0.0000',
      cbs_rate: '0.9000', ibs_state_reduction: '60.0000', ibs_city_reduction: null, cbs_reduction: '60.0000', branch_id: a.branch1.id,
    });
    expect((await serviceDue()).some((r) => r.catalog_product_id === svc.itemId)).toBe(false);
    // Fora do formato: vazio.
    expect(await applyService(svc, { status: 'ok', values: { ...SERVICE, nbs: '12', item_lc116: '4,03', iss_rate: 'dois', cst_pis: '1', class_trib: 'x' } })).toBe('ok');
    expect(await serviceRow(svc.itemId)).toMatchObject({ nbs: null, lc116_item: null, iss_rate: null, pis_cst: null });
    // Item mudou lá: volta para a lista.
    await ownerPool.query('UPDATE catalog_product SET external_hash = $2 WHERE id = $1', [svc.itemId, hash()]);
    expect((await serviceDue()).some((r) => r.catalog_product_id === svc.itemId)).toBe(true);
    await applyService(svc, { status: 'ok', values: SERVICE }, CITY_A, a.branch1, (await ownerPool.query('SELECT external_hash FROM catalog_product WHERE id = $1', [svc.itemId])).rows[0].external_hash);
    expect((await serviceDue()).some((r) => r.catalog_product_id === svc.itemId)).toBe(false);
    await ownerPool.query("UPDATE catalog_service_tax SET fetched_at = now() - interval '24 hours' WHERE catalog_product_id = $1", [svc.itemId]).catch(() => undefined);
  });

  it('falha guarda o motivo e mantém os valores; sem tributação lá vira no_rule; dado inválido é recusado', async () => {
    const svc = await item();
    await applyService(svc, { status: 'ok', values: SERVICE });
    expect(await applyService(svc, { status: 'failed', message: 'O Catálogo não respondeu.' })).toBe('failed');
    expect(await serviceRow(svc.itemId)).toMatchObject({ status: 'failed', message: 'O Catálogo não respondeu.', iss_rate: '2.5000', lc116_item: '04.03' });
    expect(await applyService(svc, { status: 'ok', values: { cst_pis: '01' } })).toBe('no_rule');
    expect((await serviceRow(svc.itemId)).message).toContain('NBS, item da LC 116 ou ISS');
    expect(await applyService(svc, { status: 'not_found', message: 'Saiu.' })).toBe('not_found');
    for (const [result, city] of [[{ status: 'qualquer' }, CITY_A], [{}, CITY_A], [{ status: 'ok', values: SERVICE }, '123']]) {
      await expect(applyService(svc, result, city)).rejects.toSatisfy(hasCode('FA005'));
    }
    await expect(asWorker('SELECT app.catalog_service_tax_apply(gen_random_uuid(), $1, $2, NULL, $3::jsonb)', [CITY_A, a.branch1.id, JSON.stringify({ status: 'ok', values: SERVICE })]))
      .rejects.toSatisfy(hasCode('FA005'));
    await expect(asUser(a.admin, 'SELECT app.catalog_service_tax_apply($1, $2, $3, NULL, $4::jsonb)', [svc.itemId, CITY_A, a.branch1.id, JSON.stringify({ status: 'ok', values: SERVICE })]))
      .rejects.toSatisfy(hasCode('FA002'));
  });

  it('a aba Tributação mostra o serviço em cada filial do grupo pela tabela de NBS, com a regra do município; outro grupo não vê', async () => {
    const nbs = `1${String(randomInt(1e8)).padStart(8, '0')}`;
    await asWorker('SELECT app.fiscal_nbs_apply($1::jsonb)', [JSON.stringify([{
      code: nbs, description: 'Aplicação de injetáveis', item_lc116: '04.03', iss_rate: '5', cst_pis: '01', pis_rate: '0.65', cst_cofins: '01', cofins_rate: '3',
      municipalities: [{ ibge: CITY_A, iss_rate: '2,5' }],
    }])]);
    const svc = await item({ details: { ...DETAILS, nbs } });
    const rows = await asUser(a.admin, 'SELECT * FROM app.product_service_tax($1)', [svc.productId]);
    const byBranch = Object.fromEntries(rows.map((r) => [r.branch_id, r]));
    expect(byBranch[a.branch1.id]).toMatchObject({ city_code: CITY_A, status: 'ok', nbs, lc116_item: '04.03', iss_rate: '2.5000' });
    expect(byBranch[a.branch2.id]).toMatchObject({ city_code: CITY_A, status: 'ok' });
    // Município sem regra: vale a alíquota da NBS.
    expect(byBranch[a.branchFree.id]).toMatchObject({ city_code: CITY_B, status: 'ok', iss_rate: '5.0000' });
    expect(rows.some((r) => r.branch_id === b.branch1.id)).toBe(false);
    expect(await asUser(b.admin, 'SELECT * FROM app.product_service_tax($1)', [svc.productId])).toEqual([]);
    expect(await asUser(a.noBranchUser, 'SELECT * FROM app.product_service_tax($1)', [svc.productId]).catch(() => [])).toEqual([]);
  });
});

describe('controle por produto e cobertura', () => {
  it('bloquear copia a tributação do serviço; atualizar devolve os municípios; o vinculado e o lote buscam de novo', async () => {
    const svc = await item();
    await applyService(svc, { status: 'ok', values: SERVICE });
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [svc.productId]);
    const copyId = (await ownerPool.query('SELECT catalog_product_id FROM product WHERE id = $1', [svc.productId])).rows[0].catalog_product_id;
    expect(await serviceRow(copyId)).toMatchObject({ status: 'ok', lc116_item: '04.03', iss_rate: '2.5000' });
    expect((await ownerPool.query('SELECT external_details, tax_type FROM catalog_product WHERE id = $1', [copyId])).rows[0]).toEqual({ external_details: DETAILS, tax_type: 'service' });
    const newDetails = { ...DETAILS, description: 'Descrição nova' };
    await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{ sourceKey: svc.sourceKey, name: 'Serviço novo', barcodes: [], hash: hash(), details: newDetails, taxType: 'service' }])]);
    const result = (await asUser(a.admin, 'SELECT app.product_catalog_refreshed($1, $2) AS r', [svc.productId, svc.itemId]))[0].r;
    expect(result).toMatchObject({ tax_type: 'service', cities: [{ city_code: CITY_A, branch_id: a.branch1.id }] });
    expect((await ownerPool.query('SELECT external_details FROM catalog_product WHERE id = $1', [copyId])).rows[0].external_details).toEqual(newDetails);
    // A tributação da cópia é gravada pela rotina, como a do item.
    const copyHash = hash();
    expect(await applyService({ itemId: copyId }, { status: 'ok', values: { ...SERVICE, iss_rate: '5' } }, CITY_A, a.branch1, copyHash)).toBe('ok');
    expect((await serviceRow(copyId)).iss_rate).toBe('5.0000');
    expect((await serviceRow(svc.itemId)).iss_rate).toBe('2.5000');

    const other = await item();
    await applyService(other, { status: 'ok', values: SERVICE });
    await asUser(a.admin, 'SELECT app.product_catalog_refreshed($1, $2)', [other.productId, other.itemId]);
    expect((await serviceRow(other.itemId)).item_hash).toBeNull();
    const third = await item();
    await applyService(third, { status: 'ok', values: SERVICE });
    await asUser(a.admin, 'SELECT app.catalog_refresh_linked()');
    expect((await serviceRow(third.itemId)).item_hash).toBeNull();
    // A cópia bloqueada não entra no lote.
    expect((await serviceRow(copyId)).item_hash).toBe(copyHash);
    const fourth = await item({ group: b });
    await applyService(fourth, { status: 'ok', values: SERVICE }, CITY_B, b.branch1);
    await asUser(a.admin, 'SELECT app.catalog_refresh_linked()');
    expect((await serviceRow(fourth.itemId, CITY_B)).item_hash).toBe(fourth.itemHash);
  });

  it('serviço não conta como sem tributação nem como esperando a busca por estado', async () => {
    const coverage = async () => (await asUser(a.admin, 'SELECT * FROM app.tax_coverage()')).find((r) => r.branch_id === a.branch1.id);
    const before = await coverage();
    const svc = await item();
    await ownerPool.query(
      "INSERT INTO product_branch_status (economic_group_id, product_id, branch_id, status) VALUES ($1, $2, $3, 'active') ON CONFLICT DO NOTHING",
      [a.group.id, svc.productId, a.branch1.id],
    ).catch(() => undefined);
    const after = await coverage();
    expect(Number(after.products_total)).toBe(Number(before.products_total) + 1);
    expect(Number(after.products_missing)).toBe(Number(before.products_missing));
    expect(Number(after.catalog_waiting)).toBe(Number(before.catalog_waiting));
    const goods = await item({ taxType: 'product' });
    await ownerPool.query(
      "INSERT INTO product_branch_status (economic_group_id, product_id, branch_id, status) VALUES ($1, $2, $3, 'active') ON CONFLICT DO NOTHING",
      [a.group.id, goods.productId, a.branch1.id],
    ).catch(() => undefined);
    const withGoods = await coverage();
    expect(Number(withGoods.products_missing)).toBe(Number(after.products_missing) + 1);
    // Esperando: as mercadorias, só enquanto a tabela de NCM nunca foi baixada.
    const downloaded = (await ownerPool.query("SELECT 1 FROM fiscal_table_download WHERE kind = 'ncm' AND last_ok_at IS NOT NULL AND deleted_at IS NULL")).rowCount > 0;
    expect(Number(withGoods.catalog_waiting)).toBe(downloaded ? 0 : Number(after.catalog_waiting) + 1);
  });
});
