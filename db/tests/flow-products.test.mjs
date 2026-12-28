import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Lista de produtos da filial para o Flow (contrato, seção 6): só o ativo e à venda na filial, com o
// preço e o estoque da filial, em páginas pelo código do produto.
let a;
let b;
const p = {};

const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

async function run(setup, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);
const asWorker = (fn) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)"), fn);
const page = (branch, after, limit) =>
  asWorker(async (c) => (await c.query('SELECT * FROM app.flow_products($1, $2, $3)', [branch.id, after, limit])).rows);
const branchKey = (id) => asWorker(async (c) => (await c.query('SELECT * FROM app.flow_branch_key($1)', [id])).rows[0]);

/** Produto do grupo: { catalog: {...} } liga ao Catálogo; price é o preço da rede. */
async function product(group, admin, { price = 10, catalog = null, ...data } = {}) {
  const catalogProductId = catalog
    ? (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [JSON.stringify({ sourceKey: `fp-${tag()}`, name: `Catálogo ${tag()}`, ...catalog })])).rows[0].id
    : undefined;
  const barcode = gtin();
  return asUser(admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: `Produto ${tag()}`, barcode, catalogProductId, ...data }),
    ]);
    if (price !== null) await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, price]);
    const row = (await c.query('SELECT code, display_name FROM v_product WHERE id = $1', [rows[0].id])).rows[0];
    return { id: rows[0].id, code: String(row.code), name: row.display_name, barcode };
  });
}
const stockIn = (prod, branch, quantity) => asUser(a.admin, (c) => c.query('SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
  productLookup: prod.barcode, branchId: branch.id, direction: 'in', quantity, reason: 'Teste',
})]));
const setStatus = (prod, branches, status) => asUser(a.admin, (c) =>
  c.query('SELECT app.set_product_status($1, $2, $3, $4)', [prod.id, branches.map((x) => x.id), status, 'Motivo do teste']));
const codesOf = (rows) => rows.map((r) => String(r.code));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // A loja referência é outra: as filiais 1 e 2 podem ter preço próprio.
  await ownerPool.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, a.branchFree.id]);
  await asUser(a.admin, (c) => c.query('SELECT app.set_branch_location($1, $2, NULL)', [a.branch1.id, 'PR']));
  const level = async (n, parent) => (await ownerPool.query(
    'INSERT INTO product_category (economic_group_id, level, parent_id, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, n, parent, `Nível ${n} ${tag()}`],
  )).rows[0].id;
  const department = await level(1, null);
  const leaf = await level(3, await level(2, department));
  p.departmentName = (await ownerPool.query('SELECT name FROM product_category WHERE id = $1', [department])).rows[0].name;

  // Completo: Catálogo, categoria de 3 níveis, PMC acima do preço, estoque em duas entradas.
  p.full = await product(a.group, a.admin, {
    price: 12.9, categoryId: leaf, catalog: { activeIngredient: 'Dipirona monoidratada', manufacturer: `Fabricante ${tag()}` },
  });
  await ownerPool.query("UPDATE product SET unit = 'CX' WHERE id = $1", [p.full.id]);
  await asUser(a.admin, (c) => c.query('SELECT app.add_product_pmc($1, $2, NULL, $3)', [p.full.id, 'PR', 15]));
  await stockIn(p.full, a.branch1, 30);
  await stockIn(p.full, a.branch1, 20);
  await stockIn(p.full, a.branch2, 7);
  // Preço da filial 1 diferente do da rede; PMC igual ao preço não vira preço "de"; sem estoque.
  p.branchPrice = await product(a.group, a.admin, { price: 10, ownManufacturer: 'Fabricante próprio' });
  await asUser(a.admin, (c) => c.query('SELECT app.set_product_price($1, $2, 8.5, NULL)', [p.branchPrice.id, a.branch1.id]));
  await asUser(a.admin, (c) => c.query('SELECT app.add_product_pmc($1, $2, NULL, $3)', [p.branchPrice.id, 'PR', 8.5]));
  // Fora da loja da filial 1.
  p.inactive = await product(a.group, a.admin);
  await setStatus(p.inactive, [a.branch1], 'inactive');
  p.blocked = await product(a.group, a.admin);
  await setStatus(p.blocked, [a.branch1], 'blocked');
  p.onOrder = await product(a.group, a.admin);
  await setStatus(p.onOrder, [a.branch1], 'on_order');
  p.onlineBlocked = await product(a.group, a.admin, { onlineSaleBlocked: true });
  p.noPrice = await product(a.group, a.admin, { price: null });
  p.controlled = await product(a.group, a.admin, { catalog: { controlledClass: 'antimicrobial' } });
  p.fee = await product(a.group, a.admin, { price: 7.5 });
  await asUser(a.admin, (c) => c.query('SELECT app.set_delivery_fee_product($1)', [p.fee.id]));
  p.deleted = await product(a.group, a.admin);
  await ownerPool.query('UPDATE product SET deleted_at = now() WHERE id = $1', [p.deleted.id]);
  // Mais três comuns, para a paginação.
  p.extra = [];
  for (let i = 0; i < 3; i += 1) p.extra.push(await product(a.group, a.admin, { price: 3 + i }));
  // Outro grupo.
  p.other = await product(b.group, b.admin, { price: 99 });
  // Defesas: linha de situação ativa ligando o produto do outro grupo à filial 1 (o grupo é que
  // separa), situação excluída "ativa" do produto inativo, código de barras secundário e a taxa de
  // entrega do outro grupo.
  await ownerPool.query("INSERT INTO product_branch_status (economic_group_id, product_id, branch_id, status) VALUES ($1, $2, $3, 'active')", [b.group.id, p.other.id, a.branch1.id]);
  await ownerPool.query("INSERT INTO product_branch_status (economic_group_id, product_id, branch_id, status, deleted_at) VALUES ($1, $2, $3, 'active', now())", [a.group.id, p.inactive.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary) VALUES ($1, $2, $3, false)', [a.group.id, p.full.id, gtin()]);
  p.otherFee = await product(b.group, b.admin, { price: 4 });
  await asUser(b.admin, (c) => c.query('SELECT app.set_delivery_fee_product($1)', [p.otherFee.id]));
  // A filial 3 do grupo B tem chave e é excluída.
  await asUser(b.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [b.branchFree.id, randomBytes(48), 'flw_loja3']));
  // Filial excluída: como inexistente.
  await ownerPool.query('UPDATE branch SET deleted_at = now() WHERE id = $1', [b.branchFree.id]);
});
afterAll(closePools);

describe('lista de produtos para o Flow', () => {
  it('traz só os produtos à venda na filial, no formato do contrato', async () => {
    const rows = await page(a.branch1, null, 1000);
    expect(codesOf(rows)).toEqual([p.full, p.branchPrice, ...p.extra].map((x) => x.code));
    const [full, branchPrice] = rows;
    expect(full).toEqual({
      code: p.full.code, barcode: p.full.barcode, name: p.full.name, price: '12.90', list_price: '15.00', unit: 'CX',
      category: p.departmentName, stock: '50', manufacturer: expect.stringMatching(/^FABRICANTE /), active_ingredient: 'DIPIRONA MONOIDRATADA',
      updated_at: expect.any(Date), previous_price: null,
    });
    expect(branchPrice).toEqual({
      code: p.branchPrice.code, barcode: p.branchPrice.barcode, name: p.branchPrice.name, price: '8.50', list_price: null, unit: 'UN',
      category: null, stock: '0', manufacturer: 'FABRICANTE PRÓPRIO', active_ingredient: null,
      // Exceção da filial 1 (8,50) depois do preço da rede (10,00).
      updated_at: expect.any(Date), previous_price: '10.00',
    });
    expect(rows.map((r) => r.price)).toEqual(['12.90', '8.50', '3.00', '4.00', '5.00']);
  });

  it('usa o preço, o estoque e a situação de cada filial', async () => {
    const rows = await page(a.branch2, null, 1000);
    // Na filial 2 (sem UF, sem PMC) o inativo, o bloqueado e o sob encomenda da filial 1 voltam.
    expect(codesOf(rows)).toEqual([p.full, p.branchPrice, p.inactive, p.blocked, p.onOrder, ...p.extra].map((x) => x.code));
    expect(rows[0]).toMatchObject({ price: '12.90', list_price: null, stock: '7' });
    expect(rows[1]).toMatchObject({ price: '10.00', stock: '0' });
  });

  it('nunca traz produto de outro grupo', async () => {
    const own = await page(b.branch1, null, 1000);
    expect(codesOf(own)).toEqual([p.other.code]);
    expect(own[0]).toMatchObject({ price: '99.00', name: p.other.name });
    const ids = (await page(a.branch1, null, 1000)).map((r) => r.name);
    expect(ids).not.toContain(p.other.name);
  });

  it('pagina pelo código sem repetir nem pular', async () => {
    const all = codesOf(await page(a.branch1, null, 1000));
    const seen = [];
    let after = null;
    for (;;) {
      const rows = await page(a.branch1, after, 2);
      seen.push(...codesOf(rows));
      if (rows.length < 2) break;
      after = rows[rows.length - 1].code;
    }
    expect(seen).toEqual(all);
    expect(codesOf(await page(a.branch1, Number(all[all.length - 1]), 2))).toEqual([]);
    expect(codesOf(await page(a.branch1, Number(all[0]), 1))).toEqual([all[1]]);
  });

  it('estoque negativo e fracionado vão com ponto, sem zeros sobrando', async () => {
    await ownerPool.query("UPDATE stock_balance SET quantity = -2.500 WHERE product_id = $1 AND branch_id = $2", [p.full.id, a.branch2.id]);
    try {
      expect((await page(a.branch2, null, 1))[0].stock).toBe('-2.5');
    } finally {
      await ownerPool.query('UPDATE stock_balance SET quantity = 7 WHERE product_id = $1 AND branch_id = $2', [p.full.id, a.branch2.id]);
    }
  });

  it('confere a filial e os limites', async () => {
    await expect(page({ id: '00000000-0000-7000-8000-000000000000' }, null, 10)).rejects.toSatisfy(hasCode('FA006'));
    await expect(page(b.branchFree, null, 10)).rejects.toSatisfy(hasCode('FA006'));
    for (const [after, limit] of [[null, 0], [null, 1002], [null, null], [-1, 10]]) {
      await expect(page(a.branch1, after, limit)).rejects.toSatisfy(hasCode('FA005'));
    }
    expect(await page(a.branch1, null, 1001)).toHaveLength(5);
  });

  it('a filial existe e a chave dela', async () => {
    expect(await branchKey('00000000-0000-7000-8000-000000000000')).toEqual({ known: false, sealed: null });
    expect(await branchKey(b.branchFree.id)).toEqual({ known: false, sealed: null });
    expect(await branchKey(a.branch2.id)).toEqual({ known: true, sealed: null });
    const sealed = randomBytes(48);
    await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, sealed, 'flw_loja1']));
    expect(await branchKey(a.branch1.id)).toEqual({ known: true, sealed });
    await ownerPool.query('UPDATE branch_flow_key SET deleted_at = now() WHERE branch_id = $1', [a.branch1.id]);
    expect(await branchKey(a.branch1.id)).toEqual({ known: true, sealed: null });
  });

  it('só a rotina do Flow chama', async () => {
    await expect(asUser(a.admin, (c) => c.query('SELECT * FROM app.flow_products($1, NULL, 10)', [a.branch1.id]))).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, (c) => c.query('SELECT * FROM app.flow_branch_key($1)', [a.branch1.id]))).rejects.toSatisfy(hasCode('FA002'));
  });
});
