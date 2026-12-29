import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Mesclagem de cadastros: categorias (com as filhas), grupos de produtos, grupos de clientes e
// fabricante próprio. Quem fica recebe produtos, clientes, regras e descontos; os outros saem.
let a;
let b;
const tag = () => randomBytes(3).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const total = digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0);
    const rest = (total * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}

async function as(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const one = async (user, sql, params) => Object.values((await as(user, sql, params))[0])[0];
const category = (parent, name = `C ${tag()}`) => one(a.admin, 'SELECT app.create_product_category($1, $2)', [parent, name]);
const group = (kind, user = a.admin) => one(user, 'SELECT app.create_product_group($1, $2)', [kind, `G ${tag()}`]);
const product = (data) => one(a.admin, 'SELECT app.create_product($1::jsonb)', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin(), ...data })]);
const preview = (user, kind, keep, remove) => one(user, 'SELECT app.registry_merge_preview($1, $2, $3)', [kind, keep, remove]);
const merge = (user, kind, keep, remove) => one(user, 'SELECT app.merge_registries($1, $2, $3)', [kind, keep, remove]);
const row = async (table, id) => (await ownerPool.query(`SELECT * FROM ${table} WHERE id = $1`, [id])).rows[0];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('quem pode e o que é aceito', () => {
  it('pede a permissão products.merge e recusa escolha inválida', async () => {
    const [keep, other] = [await group('pricing'), await group('pricing')];
    await expect(preview(a.oneBranchUser, 'pricing', keep, [other])).rejects.toSatisfy(hasCode('FA002'));
    for (const [kind, k, r] of [
      ['pricing', keep, [keep]], // o que fica também sai
      ['pricing', keep, []],
      ['commission', keep, [other]], // tipo diferente
      ['pricing', keep, ['nada']],
      ['planeta', keep, [other]],
    ]) {
      await expect(preview(a.admin, kind, k, r)).rejects.toSatisfy(hasCode('FA300'));
    }
    // Cadastro de outro grupo econômico não entra.
    const foreign = await group('pricing', b.admin);
    await expect(preview(a.admin, 'pricing', keep, [foreign])).rejects.toSatisfy(hasCode('FA300'));
    // Departamento com categoria: níveis diferentes.
    const dept = await category(null);
    const cat = await category(dept);
    await expect(preview(a.admin, 'department', dept, [cat])).rejects.toSatisfy(hasCode('FA300'));
  });
});

describe('categorias', () => {
  it('junta os departamentos com as filhas de mesmo nome e leva produtos, regras, descontos e a cobertura', async () => {
    const keep = await category(null, `Fica ${tag()}`);
    const gone = await category(null, `Sai ${tag()}`);
    const keepPain = await category(keep, 'Analgésicos');
    const keepPainTab = await category(keepPain, 'Comprimidos');
    const gonePain = await category(gone, 'analgésicos');
    const gonePainTab = await category(gonePain, 'comprimidos');
    const gonePainDrop = await category(gonePain, 'Gotas');
    const goneOnly = await category(gone, `Só no que sai ${tag()}`);
    const goneOnlySub = await category(goneOnly, 'Comprimidos');
    // Dias próprios na subcategoria que sai: a criada na mescla fica com eles, não com o padrão.
    await ownerPool.query('UPDATE stock_coverage_rule SET a_min_days = 3 WHERE category_id = $1 AND deleted_at IS NULL', [gonePainDrop]);
    const p1 = await product({ categoryId: gonePainTab });
    const p2 = await product({ categoryId: goneOnlySub });
    const p3 = await product({ categoryId: gonePainDrop });
    const ruleId = await one(a.admin, 'SELECT app.create_product_rule($1::jsonb)', [JSON.stringify({ typeCode: 'commission', value: 2, level: 'category', categoryId: gonePain })]);
    const discountId = await one(a.admin, 'SELECT app.create_discount_rule($1::jsonb)', [JSON.stringify({
      name: 'Desconto do que sai', kind: 'coupon', level: 'department', categoryId: gone, percent: 5, stacking: 'cumulative', coupon: `CUP${tag()}`.toUpperCase(),
    })]);
    await ownerPool.query(
      'INSERT INTO stock_coverage_rule (economic_group_id, branch_id, category_id, a_min_days, a_max_days, b_min_days, b_max_days, c_min_days, c_max_days, d_min_days, d_max_days) VALUES ($1, NULL, $2, 1, 2, 1, 2, 1, 2, 1, 2)',
      [a.group.id, gone],
    );

    expect(await preview(a.admin, 'department', keep, [gone])).toMatchObject({ products: 3, rules: 1, discounts: 1, children: 5 });
    const done = await merge(a.admin, 'department', keep, [gone]);
    expect(done).toMatchObject({ kept: expect.stringMatching(/^FICA/), products: 3, rules: 1, discounts: 1, children: 5 });

    // Analgésicos › Comprimidos se juntou ao do que fica; Gotas e a categoria que só existia no que sai
    // foram recriadas lá.
    expect((await row('product', p1)).category_id).toBe(keepPainTab);
    const drops = await row('product_category', (await row('product', p3)).category_id);
    expect((await ownerPool.query('SELECT a_min_days FROM stock_coverage_rule WHERE category_id = $1 AND deleted_at IS NULL', [drops.id])).rows).toEqual([{ a_min_days: 3 }]);
    expect(drops).toMatchObject({ name: 'GOTAS', parent_id: keepPain, deleted_at: null });
    const moved = await row('product_category', (await row('product', p2)).category_id);
    expect(moved).toMatchObject({ name: 'COMPRIMIDOS', level: 3, deleted_at: null });
    expect((await row('product_category', moved.parent_id)).parent_id).toBe(keep);
    for (const id of [gone, gonePain, gonePainTab, gonePainDrop, goneOnly, goneOnlySub]) expect((await row('product_category', id)).deleted_at).not.toBeNull();

    // Regra e desconto: o antigo saiu e a cópia aponta para quem fica (o cupom continua).
    const oldRule = await row('product_rule', ruleId);
    expect(oldRule.deleted_at).not.toBeNull();
    const newRule = (await ownerPool.query('SELECT * FROM product_rule WHERE category_id = $1 AND deleted_at IS NULL', [keepPain])).rows;
    expect(newRule).toHaveLength(1);
    expect(newRule[0]).toMatchObject({ value: oldRule.value, level: 'category', rule_type_id: oldRule.rule_type_id });
    const oldDiscount = await row('discount_rule', discountId);
    expect(oldDiscount.deleted_at).not.toBeNull();
    const newDiscount = (await ownerPool.query('SELECT * FROM discount_rule WHERE category_id = $1 AND deleted_at IS NULL', [keep])).rows;
    expect(newDiscount.map((d) => [d.name, d.coupon])).toEqual([['DESCONTO DO QUE SAI', oldDiscount.coupon]]);
    // Cobertura: o que fica não tinha, então foi a do que sai.
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM stock_coverage_rule WHERE category_id = $1 AND deleted_at IS NULL', [keep])).rows[0].n).toBe(1);

    // Registro da mesclagem.
    const log = (await ownerPool.query('SELECT * FROM registry_merge WHERE kept_id = $1', [keep])).rows;
    expect(log).toHaveLength(1);
    expect(log[0]).toMatchObject({ kind: 'department', merged_by: a.admin.id, counts: expect.objectContaining({ products: 3 }) });
    expect(log[0].merged.map((m) => m.id)).toEqual([gone]);
    const history = await one(a.admin, 'SELECT app.registry_merge_history()');
    expect(history[0]).toMatchObject({ kind: 'department', merged_by: expect.any(String) });
  });
});

describe('cupom de desconto', () => {
  it('o departamento que fica entra no lugar do que sai, sem repetir', async () => {
    const [keep, gone] = [await category(null), await category(null)];
    const coupon = (departmentIds) => one(a.admin, 'SELECT app.create_coupon_campaign($1::jsonb)', [JSON.stringify({
      name: `Junta ${tag()}`, origin: 'code', discountKind: 'percent', discountValue: 10, code: `J${tag()}`, departmentIds,
    })]);
    const [only, both] = [await coupon([gone]), await coupon([keep, gone])];
    await merge(a.admin, 'department', keep, [gone]);
    for (const id of [only, both]) {
      const { rows } = await ownerPool.query('SELECT category_id FROM coupon_campaign_department WHERE campaign_id = $1 AND deleted_at IS NULL', [id]);
      expect(rows.map((r) => r.category_id)).toEqual([keep]);
    }
  });
});

describe('grupos', () => {
  it('grupo de preço: produtos e regras vão para quem fica; o que sai é excluído', async () => {
    const [keep, gone] = [await group('pricing'), await group('pricing')];
    const p = await product({ pricingGroupId: gone });
    await one(a.admin, 'SELECT app.create_product_rule($1::jsonb)', [JSON.stringify({ typeCode: 'commission', value: 1, level: 'pricing_group', productGroupId: gone })]);
    expect(await merge(a.admin, 'pricing', keep, [gone])).toMatchObject({ products: 1, rules: 1 });
    expect((await row('product', p)).pricing_group_id).toBe(keep);
    expect((await row('product_group', gone)).deleted_at).not.toBeNull();
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM product_rule WHERE product_group_id = $1 AND deleted_at IS NULL', [keep])).rows[0].n).toBe(1);
  });

  it('grupo de clientes: clientes e descontos vão para quem fica', async () => {
    const keep = await one(a.admin, 'SELECT app.save_customer_group(NULL, $1)', [`Fica ${tag()}`]);
    const gone = await one(a.admin, 'SELECT app.save_customer_group(NULL, $1)', [`Sai ${tag()}`]);
    const customer = await one(a.admin, 'SELECT app.create_customer($1::jsonb)', [JSON.stringify({
      personType: 'individual', document: cpf(), name: `Cliente ${tag()}`,
    })]);
    await as(a.admin, 'SELECT app.set_customer_group($1, $2)', [customer, gone]);
    await one(a.admin, 'SELECT app.create_discount_rule($1::jsonb)', [JSON.stringify({
      name: 'Grupo', kind: 'customer_group', level: 'store_default', percent: 5, stacking: 'cumulative', customerGroupId: gone,
    })]);
    expect(await merge(a.admin, 'customer_group', keep, [gone])).toMatchObject({ customers: 1, discounts: 1 });
    expect((await row('customer', customer)).customer_group_id).toBe(keep);
    expect((await row('customer_group', gone)).deleted_at).not.toBeNull();
  });
});

describe('fabricante próprio', () => {
  it('troca o nome nos produtos sem Catálogo, sem diferença de maiúsculas', async () => {
    const name = `Lab ${tag()}`;
    const p1 = await product({ ownManufacturer: name.toUpperCase() });
    const p2 = await product({ ownManufacturer: ` ${name.toLowerCase()} ` });
    const kept = `${name} Ltda`;
    await product({ ownManufacturer: kept });
    const options = await one(a.admin, "SELECT app.registry_merge_options('manufacturer')");
    expect(options.filter((o) => o.name.toLowerCase() === name.toLowerCase())).toEqual([expect.objectContaining({ uses: 2 })]);
    expect(await merge(a.admin, 'manufacturer', kept, [name])).toMatchObject({ products: 2 });
    for (const id of [p1, p2]) expect((await row('product', id)).own_manufacturer).toBe(kept.toUpperCase());
  });
});

describe('estrutura', () => {
  it('toda chave estrangeira para os cadastros mesclados é tratada', async () => {
    const { rows } = await ownerPool.query(`
      SELECT confrelid::regclass::text AS target, conrelid::regclass::text AS tbl, a.attname AS col
        FROM pg_constraint k JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = k.conkey[1]
       WHERE k.contype = 'f' AND confrelid::regclass::text IN ('product_category', 'product_group', 'customer_group')
       ORDER BY 1, 2, 3`);
    // Uma tabela nova que aponte para eles precisa entrar na mesclagem (0246) e nesta lista.
    expect(rows.map((r) => `${r.target} <- ${r.tbl}.${r.col}`)).toEqual([
      'customer_group <- customer.customer_group_id',
      'customer_group <- discount_rule.customer_group_id',
      'product_category <- coupon_campaign_department.category_id',
      'product_category <- discount_rule.category_id',
      'product_category <- product.category_id',
      'product_category <- product_abc_category_rule.category_id',
      'product_category <- product_category.parent_id',
      'product_category <- product_rule.category_id',
      'product_category <- stock_coverage_rule.category_id',
      'product_group <- discount_rule.product_group_id',
      'product_group <- product.commission_group_id',
      'product_group <- product.price_family_id',
      'product_group <- product.pricing_group_id',
      'product_group <- product.purchase_group_id',
      'product_group <- product_rule.product_group_id',
    ]);
  });
});
