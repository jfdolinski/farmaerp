import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Aba Condições do produto: descontos, cupons e regras que alcançam o produto, por situação.

let a;
let b;
let manufacturer;
const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const one = async (client, sql, params) => (await client.query(sql, params)).rows[0].id;
const discount = (client, data = {}) => one(client, 'SELECT app.create_discount_rule($1::jsonb) AS id', [JSON.stringify({
  name: `Desconto ${tag()}`, kind: 'product', level: 'store_default', percent: 10, stacking: 'cumulative', ...data,
})]);
const rule = (client, data = {}) => one(client, 'SELECT app.create_product_rule($1::jsonb) AS id', [JSON.stringify({
  typeCode: 'commission', level: 'store_default', value: 1, ...data,
})]);
const coupon = (client, data = {}) => one(client, 'SELECT app.create_coupon_campaign($1::jsonb) AS id', [JSON.stringify({
  name: `C ${tag()}`, origin: 'code', discountKind: 'percent', discountValue: 10, code: `X${tag()}`, ...data,
})]);
const category = (client, parent) => one(client, 'SELECT app.create_product_category($1, $2) AS id', [parent, `C ${tag()}`]);
const group = (client, kind) => one(client, 'SELECT app.create_product_group($1, $2) AS id', [kind, `G ${tag()}`]);

/** Produto com um alvo em cada nível; tudo fica na transação do teste, que é desfeita. */
async function fullProduct(client, extra = {}) {
  const department = await category(client, null);
  const middle = await category(client, department);
  const subcategory = await category(client, middle);
  const priceFamily = await group(client, 'price_family');
  const pricing = await group(client, 'pricing');
  const commission = await group(client, 'commission');
  const code = gtin();
  const catalog = (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [JSON.stringify({
    sourceKey: `cond-${tag()}`, name: `Item ${tag()}`, manufacturer: manufacturer.name, barcodes: [code],
  })])).rows[0].id;
  const id = await one(client, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({
    displayName: `Produto ${tag()}`, barcode: code, catalogProductId: catalog, categoryId: subcategory,
    priceFamilyId: priceFamily, pricingGroupId: pricing, commissionGroupId: commission, ...extra,
  })]);
  return { id, code, department, middle, subcategory, priceFamily, pricing, commission };
}
const conditions = async (client, product, status = 'active', page = 1) =>
  (await client.query('SELECT app.product_conditions($1, $2, $3) AS r', [product, status, page])).rows[0].r;
const ids = (result) => result.rows.map((row) => row.id);
const find = (result, id) => result.rows.find((row) => row.id === id);

/** Pessoa com estas permissões: na rede inteira ou só na filial. */
async function person(codes, branch = null) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Pessoa ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Perfil ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, codes]);
  for (const allowed of branch ? [branch] : [a.branch1, a.branch2]) {
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, allowed.id]);
  }
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch?.id ?? null]);
  return user;
}
/** A mesma transação vista por outra pessoa. */
const as = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const name = `Fabricante ${tag()}`;
  await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb)', [JSON.stringify({ sourceKey: `fab-${tag()}`, name: 'Base', manufacturer: name, barcodes: [gtin()] })]);
  manufacturer = (await ownerPool.query('SELECT id, name FROM catalog_manufacturer WHERE name = upper($1)', [name])).rows[0];
});
afterAll(closePools);

describe('condições do produto', () => {
  it('traz descontos e regras de todos os níveis que alcançam o produto, e só eles', async () => {
    await asUser(a.admin.id, async (client) => {
      const item = await fullProduct(client);
      const other = await fullProduct(client);
      const targets = (p) => [
        ['product', { productLookup: p.code }],
        ['price_family', { productGroupId: p.priceFamily }],
        ['subcategory', { categoryId: p.subcategory }],
        ['category', { categoryId: p.middle }],
        ['department', { categoryId: p.department }],
        ['pricing_group', { productGroupId: p.pricing }],
        ['commission_group', { productGroupId: p.commission }],
      ];
      const reach = [];
      for (const [level, target] of [...targets(item), ['manufacturer', { manufacturerId: manufacturer.id }], ['store_default', {}]]) {
        reach.push([level, await discount(client, { level, ...target }), await rule(client, { level, ...target })]);
      }
      const outside = [];
      for (const [level, target] of targets(other)) {
        outside.push(await discount(client, { level, ...target }), await rule(client, { level, ...target }));
      }
      const result = await conditions(client, item.id);
      for (const [level, discountId, ruleId] of reach) {
        expect(find(result, discountId)).toMatchObject({ source: 'discount', level, status: 'active', branches: [], note: null });
        // Das regras do mesmo tipo só a do produto, a mais específica, está valendo.
        expect(find(result, ruleId)).toMatchObject({ source: 'rule', level, note: level === 'product' ? null : 'overridden' });
      }
      expect(ids(result).filter((id) => outside.includes(id))).toEqual([]);
      expect(result.network).toBe(true);
    });
  });

  it('separa em vigor, agendadas, vencidas e canceladas; à vista vem com a condição', async () => {
    await asUser(a.admin.id, async (client) => {
      const item = await fullProduct(client);
      const target = { level: 'product', productLookup: item.code };
      const cash = await discount(client, { ...target, kind: 'payment_method', paymentMethod: 'cash', percent: 7, branchId: a.branch1.id });
      const later = await discount(client, { ...target, validFrom: '2099-01-01T03:00:00Z' });
      const past = await discount(client, { ...target, validFrom: '2026-01-01T03:00:00Z', validTo: '2026-02-01T03:00:00Z' });
      const canceled = await discount(client, { ...target, reason: 'Campanha errada' });
      await client.query('SELECT app.end_discount_rule($1)', [canceled]);
      const oldRule = await rule(client, { ...target, typeCode: 'cashback', value: 3, validFrom: '2026-01-01T03:00:00Z', validTo: '2026-02-01T02:59:59.999Z' });

      const active = await conditions(client, item.id);
      expect(find(active, cash)).toMatchObject({ branches: [expect.any(String)], data: { kind: 'payment_method', payment_method: 'cash', percent: 7 } });
      for (const id of [later, past, canceled, oldRule]) expect(ids(active)).not.toContain(id);
      expect(ids(await conditions(client, item.id, 'scheduled'))).toContain(later);
      expect(ids(await conditions(client, item.id, 'expired'))).toEqual(expect.arrayContaining([past, oldRule]));
      const ended = await conditions(client, item.id, 'ended');
      expect(find(ended, canceled)).toMatchObject({ status: 'ended', ended_at: expect.any(String), ended_by: a.admin.name, reason: 'CAMPANHA ERRADA' });
      expect(ids(await conditions(client, item.id, 'all'))).toEqual(expect.arrayContaining([cash, later, past, canceled, oldRule]));
      // As quantidades dos filtros não dependem do filtro aberto.
      expect(ended.counts).toEqual(active.counts);
      expect(active.counts.scheduled).toBeGreaterThanOrEqual(1);
    });
  });

  it('cupom pelo departamento do produto, pausado e encerrado', async () => {
    await asUser(a.admin.id, async (client) => {
      const item = await fullProduct(client);
      const other = await fullProduct(client);
      const today = (await client.query('SELECT app.local_today()::text AS d')).rows[0].d;
      const everywhere = await coupon(client, { validFrom: today });
      const mine = await coupon(client, { validFrom: today, departmentIds: [item.department] });
      const theirs = await coupon(client, { validFrom: today, departmentIds: [other.department] });
      const result = await conditions(client, item.id);
      expect(find(result, everywhere)).toMatchObject({ source: 'coupon', level: 'store_default' });
      expect(find(result, mine)).toMatchObject({ level: 'department', target_name: expect.any(String), data: { discount_kind: 'percent', discount_value: 10 } });
      expect(ids(result)).not.toContain(theirs);
      await client.query('SELECT app.set_coupon_campaign_status($1, $2)', [mine, 'pause']);
      expect(ids(await conditions(client, item.id, 'paused'))).toContain(mine);
      await client.query('SELECT app.set_coupon_campaign_status($1, $2)', [mine, 'end']);
      expect(ids(await conditions(client, item.id, 'ended'))).toContain(mine);
    });
  });

  it('produto por peso: o leve e pague e o progressivo vêm com o aviso de que não valem', async () => {
    await asUser(a.admin.id, async (client) => {
      const item = await fullProduct(client, { unit: 'KG', soldByWeight: true });
      const target = { level: 'product', productLookup: item.code };
      const buyPay = await discount(client, { ...target, kind: 'buy_x_pay_y', percent: null, buyQuantity: 3, payQuantity: 2 });
      const fixed = await discount(client, target);
      const result = await conditions(client, item.id);
      expect(find(result, buyPay).note).toBe('weight');
      expect(find(result, fixed).note).toBeNull();
    });
  });

  it('páginas de 50, sem repetir', async () => {
    await asUser(a.admin.id, async (client) => {
      const item = await fullProduct(client);
      for (let i = 0; i < 55; i += 1) await discount(client, { level: 'product', productLookup: item.code });
      const first = await conditions(client, item.id);
      const second = await conditions(client, item.id, 'active', 2);
      expect(first.rows).toHaveLength(50);
      expect(first.total).toBeGreaterThanOrEqual(55);
      expect(ids(second).some((id) => ids(first).includes(id))).toBe(false);
    });
  });

  it('quem é só de uma filial não vê a outra nem os descontos da rede; sem permissão, produto alheio e filtro inválido: recusa', async () => {
    const local = await person(['rules.view'], a.branch1);
    const nobody = await person(['products.view']);
    await asUser(a.admin.id, async (client) => {
      const item = await fullProduct(client);
      const target = { level: 'product', productLookup: item.code };
      const here = await discount(client, { ...target, branchId: a.branch1.id });
      const there = await discount(client, { ...target, branchId: a.branch2.id });
      const network = await discount(client, target);
      await expect(client.query('SAVEPOINT s').then(() => conditions(client, item.id, 'qualquer'))).rejects.toSatisfy(hasCode('FA005'));
      await client.query('ROLLBACK TO s');
      await as(client, local);
      const result = await conditions(client, item.id);
      expect(ids(result)).toContain(here);
      expect(ids(result)).not.toContain(there);
      expect(ids(result)).not.toContain(network);
      expect(result.network).toBe(false);
      await as(client, nobody);
      await expect(conditions(client, item.id)).rejects.toSatisfy(hasCode('FA002'));
      await client.query('ROLLBACK TO s');
      await as(client, b.admin);
      await expect(conditions(client, item.id)).rejects.toSatisfy(hasCode('FA006'));
    });
  });
});
