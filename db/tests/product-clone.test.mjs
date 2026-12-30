import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Clonar o cadastro do produto: copia todo o cadastro, os preços (com permissão de preço) e as regras
// do produto (com permissão de regras); não copia códigos de barras, fornecedores, MS, estoque nem
// histórico. O Catálogo vira cópia própria desvinculada.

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
const clone = (user, productId, data) =>
  asUser(user, 'SELECT app.clone_product($1, $2::jsonb) AS r', [productId, JSON.stringify(data)]).then((r) => r[0].r);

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

async function userWith(group, codes) {
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    const { rows: [user] } = await client.query(
      'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *',
      [group.id, `Usuário ${randomBytes(3).toString('hex')}`],
    );
    const { rows: [role] } = await client.query(
      'INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING *',
      [group.id, `Perfil ${randomBytes(4).toString('hex')}`],
    );
    await client.query(
      'INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)',
      [role.id, codes],
    );
    await client.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [user.id, role.id]);
    await client.query('COMMIT');
    return user;
  } finally {
    client.release();
  }
}

/** Produto vinculado a um item do Catálogo (com MS, controle, tributação e PMC), com tudo em volta. */
async function fullProduct() {
  const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
  const itemHash = hash();
  const catalogBarcode = gtin();
  await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{
    sourceKey, name: `Item ${sourceKey}`, barcodes: [catalogBarcode], hash: itemHash, origin: '0', ncm: '30049099',
    msRegistration: '1234567890123', controlledClass: 'C1', manufacturer: 'Fabricante Clone', activeIngredient: 'Princípio',
    details: { sku: '999', unit: 'CX' },
  }])]);
  const itemId = (await ownerPool.query('SELECT id FROM catalog_product WHERE source_key = $1 AND deleted_at IS NULL', [sourceKey])).rows[0].id;
  await asWorker('SELECT app.catalog_tax_apply($1, $2, $3, $4, $5::jsonb)', [itemId, 'SP', a.branch1.id, itemHash, JSON.stringify({ status: 'ok', values: VALUES })]);
  // O Catálogo traz o valor da caixa; o fator 10 do produto dá 19,90 por unidade.
  await ownerPool.query("INSERT INTO catalog_product_pmc (catalog_product_id, state, value) VALUES ($1, 'SP', 199)", [itemId]);

  const barcode = gtin();
  const productId = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({
    displayName: `Original ${sourceKey}`, barcode, catalogProductId: itemId, usesPmc: true, onlineSaleBlocked: true,
    fractionQuantity: 10, unit: 'CX',
  })]))[0].id;
  await ownerPool.query("UPDATE product SET legacy_code = $2, own_nbs = '123456789', tax_origin = 2 WHERE id = $1", [productId, `L${randomInt(1e9)}`]);
  // Preço da rede (duas vezes: só o último vale), exceção da filial 2 e exceção encerrada na filial 1.
  for (const [branch, price] of [[null, 10], [null, 12.5], [a.branch2.id, 11], [a.branch1.id, 9], [a.branch1.id, null]]) {
    await asUser(a.admin, 'SELECT app.set_product_price($1, $2, $3, $4)', [productId, branch, price, 'teste']);
  }
  await asUser(a.admin, 'SELECT app.add_product_pmc($1, $2, $3, $4)', [productId, 'SP', '', 18]);
  await asUser(a.admin, 'SELECT app.add_product_pmc($1, $2, $3, $4)', [productId, 'SP', '', 18.5]);
  await asUser(a.admin, 'SELECT app.set_product_pricing($1, $2, $3, $4, $5)', [productId, null, 30, 7.123456, null]);
  await asUser(a.admin, 'SELECT app.set_product_pricing($1, $2, $3, $4, $5)', [productId, a.branch2.id, null, 8, null]);
  // Regras e descontos do produto: em vigor, vencido e cupom.
  const ruleType = (await ownerPool.query("SELECT id FROM rule_type WHERE code = 'max_discount'")).rows[0].id;
  await ownerPool.query(
    `INSERT INTO product_rule (economic_group_id, rule_type_id, level, product_id, value, valid_from, valid_to)
     VALUES ($1, $2, 'product', $3, 15, now(), NULL),
            ($1, $2, 'product', $3, 20, now() - interval '10 days', now() - interval '1 day')`, [a.group.id, ruleType, productId]);
  await ownerPool.query(
    `INSERT INTO discount_rule (economic_group_id, name, kind, level, product_id, percent, stacking)
     VALUES ($1, 'Desconto do produto', 'product', 'product', $2, 5, 'cumulative')`, [a.group.id, productId]);
  await ownerPool.query(
    `INSERT INTO discount_rule (economic_group_id, name, kind, level, product_id, percent, stacking, coupon)
     VALUES ($1, 'Cupom', 'coupon', 'product', $2, 5, 'cumulative', $3)`,
    [a.group.id, productId, `CUP${randomInt(1e6)}`]);
  // Tributação própria, lote na filial 1, fornecedor, código extra e estoque.
  await ownerPool.query(
    `INSERT INTO product_tax_rule (economic_group_id, product_id, tax_regime, state, cfop, origin, icms_cst, source_emitted_at)
     VALUES ($1, $2, 1, 'SP', '5405', 0, '60', now())`, [a.group.id, productId]);
  await ownerPool.query('UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2', [productId, a.branch1.id]);
  const supplierCnpj = `${randomInt(10_000_000, 99_999_999)}000100`;
  const supplierId = (await asUser(a.admin, 'SELECT app.create_supplier($1::jsonb) AS id', [
    JSON.stringify({ cnpj: withDigits(supplierCnpj.slice(0, 12)), legalName: 'Fornecedor do clone' }),
  ]))[0].id;
  await asUser(a.admin, 'SELECT app.add_product_supplier($1, $2::jsonb)', [productId, JSON.stringify({ supplierId, supplierCode: 'COD-FORN' })]);
  const batch = (await ownerPool.query(
    'SELECT app.batch_for_entry($1, $2, $3, $4, $5, NULL) AS id', [a.group.id, a.branch1.id, productId, 'L1', '2030-06-30'],
  )).rows[0].id;
  await ownerPool.query(
    `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason)
     VALUES ($1, $2, $3, $4, 'adjustment', 5, 'teste do clone')`, [a.group.id, a.branch1.id, productId, batch]);
  return { itemId, productId, barcode, catalogBarcode };
}

function withDigits(base) {
  const digit = (numbers) => {
    const weights = numbers.length === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    const sum = [...numbers].reduce((total, c, i) => total + Number(c) * weights[i], 0);
    const rest = sum % 11;
    return rest < 2 ? '0' : String(11 - rest);
  };
  const first = base + digit(base);
  return first + digit(first);
}

const one = (sql, params) => ownerPool.query(sql, params).then((r) => r.rows[0]);
const all = (sql, params) => ownerPool.query(sql, params).then((r) => r.rows);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // A loja referência é outra: as filiais 1 e 2 podem ter preço próprio.
  await ownerPool.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, a.branchFree.id]);
  await ownerPool.query("UPDATE branch SET state = 'SP' WHERE id = ANY ($1)", [[a.branch1.id, a.branch2.id, a.branchFree.id]]);
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_clone_a']);
});
afterAll(closePools);

describe('clonar o produto', () => {
  it('copia o cadastro, o Catálogo como cópia própria sem MS, a tributação, os preços vigentes e as regras', async () => {
    const src = await fullProduct();
    const result = await clone(a.admin, src.productId, { displayName: '  Clone completo  ' });
    expect(result).toMatchObject({ barcodeInternal: true, pricesSkipped: false, rulesSkipped: false });
    const source = await one('SELECT * FROM product WHERE id = $1', [src.productId]);
    const copy = await one('SELECT * FROM product WHERE id = $1', [result.id]);
    expect(String(result.code)).toBe(String(copy.code));
    expect(copy.code).not.toBe(source.code);
    expect(copy).toMatchObject({
      display_name: 'CLONE COMPLETO', uses_pmc: true, online_sale_blocked: true, unit: 'CX', kind: 'resale',
      own_nbs: '123456789', tax_origin: 2, legacy_code: null, cloned_from_id: src.productId,
      category_id: source.category_id, own_manufacturer: null,
    });
    expect(Number(copy.fraction_quantity)).toBe(10);

    // Catálogo: item próprio, desvinculado, sem MS e sem códigos de barras; tributação e PMC iguais.
    const item = await one('SELECT * FROM catalog_product WHERE id = $1', [copy.catalog_product_id]);
    expect(item.id).not.toBe(src.itemId);
    expect(item).toMatchObject({ copy_kind: 'detached', copy_of: null, copy_product_id: result.id, ms_registration: null, controlled_class: 'C1', ncm: '30049099' });
    expect(item.external_details).toEqual({ sku: '999', unit: 'CX' });
    expect((await one('SELECT count(*)::int AS n FROM catalog_product_barcode WHERE catalog_product_id = $1', [item.id])).n).toBe(0);
    const taxOf = (productId) => asUser(a.admin, 'SELECT r.* FROM app.resolve_product_tax($1, $2) r', [productId, a.branch1.id]);
    expect(await taxOf(result.id)).toEqual(await taxOf(src.productId));
    expect((await one('SELECT count(*)::int AS n FROM catalog_product_pmc WHERE catalog_product_id = $1 AND deleted_at IS NULL', [item.id])).n).toBe(1);
    expect((await asUser(a.admin, 'SELECT app.product_catalog_state($1) AS s', [result.id]))[0].s.mode).toBe('detached');

    // Um código só: o interno, principal, com o código do produto novo.
    const barcodes = await all('SELECT code, is_internal, is_primary FROM product_barcode WHERE product_id = $1 AND deleted_at IS NULL', [result.id]);
    expect(barcodes).toEqual([{ code: String(copy.code).padStart(13, '0'), is_internal: true, is_primary: true }]);
    expect(result.barcode).toBe(String(copy.code).padStart(13, '0'));

    // Preços: o vigente da rede e da filial 2; a exceção encerrada da filial 1 não vem. PMC e margem.
    const prices = await all('SELECT branch_id, price, reason FROM product_price WHERE product_id = $1 ORDER BY branch_id NULLS FIRST', [result.id]);
    expect(prices).toEqual([
      { branch_id: null, price: '12.50', reason: `CLONADO DO PRODUTO ${source.code}` },
      { branch_id: a.branch2.id, price: '11.00', reason: `CLONADO DO PRODUTO ${source.code}` },
    ]);
    expect(await all('SELECT state, pmc_region, value FROM product_pmc WHERE product_id = $1', [result.id]))
      .toEqual([{ state: 'SP', pmc_region: null, value: '18.50' }]);
    expect(await all('SELECT branch_id, margin_percent, reference_cost FROM product_pricing WHERE product_id = $1', [result.id]))
      .toEqual([{ branch_id: null, margin_percent: '30.00', reference_cost: null }]);

    // Regras: só a em vigor. Desconto nenhum vem (nem o do produto, nem o cupom).
    expect(await all('SELECT value FROM product_rule WHERE product_id = $1', [result.id])).toEqual([{ value: '15.0000' }]);
    expect(await all('SELECT name, kind FROM discount_rule WHERE product_id = $1', [result.id])).toEqual([]);
    // O desconto continua no produto de origem.
    expect((await one('SELECT count(*)::int AS n FROM discount_rule WHERE product_id = $1 AND deleted_at IS NULL', [source.id])).n)
      .toBeGreaterThan(0);

    // Tributação própria e lote por filial.
    expect((await one('SELECT count(*)::int AS n FROM product_tax_rule WHERE product_id = $1', [result.id])).n).toBe(1);
    expect(await all('SELECT branch_id, tracks_batches, status FROM product_branch_status WHERE product_id = $1 AND tracks_batches', [result.id]))
      .toEqual([{ branch_id: a.branch1.id, tracks_batches: true, status: 'active' }]);

    // Nada de fornecedor, estoque, custo nem lote.
    for (const table of ['product_supplier', 'stock_movement', 'stock_balance', 'product_cost', 'product_batch']) {
      expect((await one(`SELECT count(*)::int AS n FROM ${table} WHERE product_id = $1`, [result.id])).n, table).toBe(0);
    }

    // Auditoria: o clone no produto novo, com quem fez.
    expect(await all('SELECT kind, source, catalog_product_id, previous_catalog_product_id, user_id FROM product_catalog_event WHERE product_id = $1', [result.id]))
      .toEqual([{ kind: 'cloned', source: 'manual', catalog_product_id: item.id, previous_catalog_product_id: src.itemId, user_id: a.admin.id }]);
    // A origem não mudou.
    expect((await one('SELECT catalog_product_id FROM product WHERE id = $1', [src.productId])).catalog_product_id).toBe(src.itemId);
    expect((await one('SELECT ms_registration FROM catalog_product WHERE id = $1', [src.itemId])).ms_registration).toBe('1234567890123');
  });

  it('o PMC e o preço fábrica que valem no clone são os mesmos da origem', async () => {
    const src = await fullProduct();
    // Na origem, o Catálogo trouxe depois um PMC mais novo (com preço fábrica) que passa o da loja em SP,
    // e há PMC da loja só para a Zona Franca.
    await ownerPool.query(
      "INSERT INTO catalog_product_pmc (catalog_product_id, state, value, factory_price) VALUES ($1, 'SP', 213, 151), ($1, 'AM', 300, NULL)",
      [src.itemId]);
    await asUser(a.admin, 'SELECT app.add_product_pmc($1, $2, $3, $4)', [src.productId, 'AM', 'manaus_free_zone', 25]);
    const result = await clone(a.admin, src.productId, { displayName: 'Clone PMC' });
    const pmc = (productId, state, region) =>
      one('SELECT app.effective_pmc($1, $2, $3) AS v, app.effective_factory_price($1, $2, $3) AS f', [productId, state, region]);
    for (const [state, region] of [['SP', null], ['SP', 'free_trade_area'], ['AM', null], ['AM', 'manaus_free_zone']]) {
      expect(await pmc(result.id, state, region), `${state} ${region}`).toEqual(await pmc(src.productId, state, region));
    }
    expect((await pmc(result.id, 'SP', null)).v).toBe('21.30');
    // Só o PMC da loja que vale veio; o do Catálogo ficou com uma linha por estado.
    expect(await all('SELECT state, pmc_region, value FROM product_pmc WHERE product_id = $1', [result.id]))
      .toEqual([{ state: 'AM', pmc_region: 'manaus_free_zone', value: '25.00' }]);
    const copyItem = (await one('SELECT catalog_product_id FROM product WHERE id = $1', [result.id])).catalog_product_id;
    expect(await all('SELECT state, value FROM catalog_product_pmc WHERE catalog_product_id = $1 AND deleted_at IS NULL ORDER BY state', [copyItem]))
      .toEqual([{ state: 'AM', value: '300.00' }, { state: 'SP', value: '213.00' }]);
  });

  it('o fator próprio do código principal vem no clone, e o PMC continua o mesmo', async () => {
    const src = await fullProduct();
    await ownerPool.query('UPDATE product_barcode SET fraction_quantity = 5 WHERE product_id = $1 AND is_primary', [src.productId]);
    await ownerPool.query("INSERT INTO catalog_product_pmc (catalog_product_id, state, value) VALUES ($1, 'SP', 213)", [src.itemId]);
    const result = await clone(a.admin, src.productId, { displayName: 'Clone fator' });
    expect((await one('SELECT fraction_quantity::float AS f FROM product_barcode WHERE product_id = $1', [result.id])).f).toBe(5);
    expect((await one("SELECT app.effective_pmc($1, 'SP', NULL) AS v", [result.id])).v).toBe('42.60');
  });

  it('produto sem Catálogo: copia fabricante e NCM próprios; usa o código de barras informado', async () => {
    const productId = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({
      displayName: 'Sem catálogo', barcode: gtin(), ownManufacturer: 'Fábrica própria', kind: 'service',
    })]))[0].id;
    await ownerPool.query("UPDATE product SET own_ncm = '30049099', own_cest = '1300100' WHERE id = $1", [productId]);
    const code = gtin();
    const result = await clone(a.admin, productId, { displayName: 'Sem catálogo (cópia)', barcode: code });
    expect(result).toMatchObject({ barcode: code, barcodeInternal: false, pricesSkipped: false, rulesSkipped: false });
    expect(await one('SELECT catalog_product_id, own_manufacturer, own_ncm, own_cest, kind FROM product WHERE id = $1', [result.id]))
      .toEqual({ catalog_product_id: null, own_manufacturer: 'FÁBRICA PRÓPRIA', own_ncm: '30049099', own_cest: '1300100', kind: 'service' });
    expect(await all('SELECT kind, catalog_product_id FROM product_catalog_event WHERE product_id = $1', [result.id]))
      .toEqual([{ kind: 'cloned', catalog_product_id: null }]);
    // O código já usado por outro produto é recusado como no cadastro.
    await expect(clone(a.admin, productId, { displayName: 'Repete', barcode: code })).rejects.toSatisfy((e) => e.constraint === 'product_barcode_code_active_key');
  });

  it('o código interno não repete o de outro produto', async () => {
    const productId = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'Base', barcode: gtin() })]))[0].id;
    // O próximo código de produto já é código interno de outro produto.
    const next = Number((await one("SELECT max(code) AS m FROM product WHERE economic_group_id = $1", [a.group.id])).m) + 1;
    await asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [productId, JSON.stringify({ code: String(next), isInternal: true })]);
    const result = await clone(a.admin, productId, { displayName: 'Base 2' });
    expect(String(result.code)).toBe(String(next));
    expect(result).toMatchObject({ barcode: `${next}01`.padStart(13, '0'), barcodeInternal: true });
  });

  it('sem permissão de preço ou de regras, clona sem eles e avisa', async () => {
    const src = await fullProduct();
    const manager = await userWith(a.group, ['products.manage']);
    const result = await clone(manager, src.productId, { displayName: 'Sem preço' });
    expect(result).toMatchObject({ pricesSkipped: true, rulesSkipped: true });
    for (const table of ['product_price', 'product_pmc', 'product_pricing', 'product_rule', 'discount_rule']) {
      expect((await one(`SELECT count(*)::int AS n FROM ${table} WHERE product_id = $1`, [result.id])).n, table).toBe(0);
    }
    // O resto do cadastro vem.
    expect((await one('SELECT uses_pmc FROM product WHERE id = $1', [result.id])).uses_pmc).toBe(true);
    const pricer = await userWith(a.group, ['products.manage', 'products.price']);
    expect(await clone(pricer, src.productId, { displayName: 'Com preço' })).toMatchObject({ pricesSkipped: false, rulesSkipped: true });
    // Sem nada para copiar, não há aviso.
    const bare = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'Vazio', barcode: gtin() })]))[0].id;
    expect(await clone(manager, bare, { displayName: 'Vazio 2' })).toMatchObject({ pricesSkipped: false, rulesSkipped: false });
  });

  it('quem não cadastra produto, outro grupo, produto inexistente e descrição vazia são recusados', async () => {
    const productId = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'Protegido', barcode: gtin() })]))[0].id;
    const viewer = await userWith(a.group, ['products.view', 'products.price']);
    await expect(clone(viewer, productId, { displayName: 'X' })).rejects.toSatisfy(hasCode('FA002'));
    await expect(clone(b.admin, productId, { displayName: 'X' })).rejects.toSatisfy(hasCode('FA006'));
    await expect(clone(a.admin, '019b0000-0000-7000-8000-000000000000', { displayName: 'X' })).rejects.toSatisfy(hasCode('FA006'));
    await expect(clone(a.admin, productId, { displayName: '   ' })).rejects.toSatisfy(hasCode('FA216'));
    expect((await one('SELECT count(*)::int AS n FROM product WHERE cloned_from_id = $1', [productId])).n).toBe(0);
  });
});
