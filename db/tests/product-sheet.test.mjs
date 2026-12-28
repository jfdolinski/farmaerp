import { randomBytes, randomInt, randomUUID } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, closePools, createFixtures, ownerPool, setUser } from './helpers.mjs';

// Manutenção de produtos em planilha (0304): leitura por páginas e gravação tudo ou nada.

let a;
let b;

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base.split('').reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const tag = () => `T${randomBytes(5).toString('hex')}`.toUpperCase();

/** Transação desfeita no fim, com o administrador do grupo (o dono das tabelas prepara o cenário). */
async function inOwnerTransaction(fn) {
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, a.admin.id);
    await fn(client);
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}

const create = async (client, data = {}) =>
  (await client.query('SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: 'Produto Planilha', barcode: gtin(), ...data }),
  ])).rows[0].id;
const productOf = async (client, id) => (await client.query('SELECT * FROM product WHERE id = $1', [id])).rows[0];
const rowOf = async (client, id) => (await client.query('SELECT app.product_sheet_rows($1) AS r', [[id]])).rows[0].r[0];
const sheet = async (client, filters = {}, { sort = 'name', desc = false, offset = 0, limit = 200 } = {}) =>
  (await client.query('SELECT app.product_sheet($1::jsonb, $2, $3, $4, $5) AS s', [
    JSON.stringify(filters), sort, desc, offset, limit,
  ])).rows[0].s;
/** Item como a tela manda: a versão e o preço/status que a linha mostrava. */
const item = async (client, id, changes) => {
  const row = await rowOf(client, id);
  return { id, version: String(row.version), changes, was: { price: row.price, status: row.status } };
};
const save = async (client, items, reason = null) =>
  (await client.query('SELECT app.save_product_sheet($1::jsonb, $2) AS r', [JSON.stringify(items), reason])).rows[0].r;
const errorsOf = (result) => result.errors.map((e) => [e.product_id, e.field, e.code]);
const prices = async (client, id) =>
  (await client.query(
    'SELECT branch_id, price::text, reason, updated_by FROM product_price WHERE product_id = $1 ORDER BY created_at, id', [id],
  )).rows;
const setPrice = (client, id, branch, price) =>
  client.query('SELECT app.set_product_price($1, $2, $3, NULL)', [id, branch, price]);
const adjust = async (client, id, branch, quantity) =>
  client.query('SELECT app.adjust_stock($1::jsonb)', [JSON.stringify({
    productLookup: (await rowOf(client, id)).barcode, branchId: branch.id, direction: 'in', quantity, reason: 'Saldo de teste',
  })]);
const newGroup = async (client, kind) =>
  (await client.query('SELECT app.create_product_group($1, $2) AS id', [kind, tag()])).rows[0].id;
const newSubcategory = async (client) => {
  const path = [];
  for (let level = 0; level < 3; level += 1) {
    path.push((await client.query('SELECT app.create_product_category($1, $2) AS id', [path.at(-1) ?? null, tag()])).rows[0].id);
  }
  return { department: path[0], category: path[1], subcategory: path[2] };
};
const newCatalogProduct = async (client) => {
  const { rows: [maker] } = await client.query('INSERT INTO catalog_manufacturer (name) VALUES ($1) RETURNING id', [`LAB ${tag()}`]);
  return (await client.query(
    "INSERT INTO catalog_product (source_key, name, manufacturer_id, ncm) VALUES ($1, 'Item do Catálogo', $2, '30049099') RETURNING id",
    [tag(), maker.id],
  )).rows[0].id;
};
const setState = (client) => client.query("UPDATE branch SET state = 'PR' WHERE company_id = $1", [a.company.id]);

/** Confere o código levantado e segue na mesma transação. */
async function fails(client, run, code) {
  await client.query('SAVEPOINT attempt');
  await expect(run()).rejects.toMatchObject({ code });
  await client.query('ROLLBACK TO SAVEPOINT attempt');
}

/** Usuário da filial 1 com as permissões informadas em todas as filiais (ou só numa, com scope). */
async function userWith(client, codes, { scope = null } = {}) {
  const { rows: [user] } = await client.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Usuário ${tag()}`],
  );
  const { rows: [role] } = await client.query(
    'INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Perfil ${tag()}`],
  );
  await client.query(
    'INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, codes],
  );
  await client.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await client.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, scope?.id ?? null]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // A loja referência é outra: as filiais 1 e 2 podem ter preço próprio.
  await ownerPool.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, a.branchFree.id]);
});
afterAll(closePools);

describe('gravação', () => {
  it('grava só o campo enviado: o resto do cadastro e o vínculo com o Catálogo ficam como estavam', () =>
    inOwnerTransaction(async (client) => {
      const { subcategory } = await newSubcategory(client);
      const id = await create(client, {
        catalogProductId: await newCatalogProduct(client), categoryId: subcategory, usesPmc: true, onlineSaleBlocked: true,
        fractionQuantity: 2.5, unit: 'CX', commissionGroupId: await newGroup(client, 'commission'),
        pricingGroupId: await newGroup(client, 'pricing'), priceFamilyId: await newGroup(client, 'price_family'),
      });
      await client.query('SELECT app.set_product_tax_info($1, $2)', [
        id, JSON.stringify({ taxOrigin: '2', ownNcm: '30049099', ownCest: '13.001.00' }),
      ]);
      const before = await productOf(client, id);
      expect(before.own_cest).toBe('1300100');
      const linkEvents = async () =>
        (await client.query('SELECT count(*)::int AS n FROM product_catalog_event WHERE product_id = $1', [id])).rows[0].n;
      const events = await linkEvents();

      expect(await save(client, [await item(client, id, { displayName: ' novo nome ' })])).toEqual({ saved: 1, errors: [] });

      const after = await productOf(client, id);
      expect(after.display_name).toBe('NOVO NOME');
      for (const key of Object.keys(before)) {
        if (!['display_name', 'search_text', 'version', 'updated_at', 'updated_by'].includes(key)) {
          expect(after[key], key).toEqual(before[key]);
        }
      }
      expect(Number(after.version)).toBe(Number(before.version) + 1);
      expect(await linkEvents()).toBe(events);
      expect(await prices(client, id)).toEqual([]);
    }));

  it('grava todos os campos editáveis de vários produtos', () =>
    inOwnerTransaction(async (client) => {
      const { subcategory } = await newSubcategory(client);
      const commissionGroupId = await newGroup(client, 'commission');
      const pricingGroupId = await newGroup(client, 'pricing');
      const priceFamilyId = await newGroup(client, 'price_family');
      const first = await create(client);
      const second = await create(client);
      const changes = {
        displayName: 'Tudo Mudou', ownManufacturer: 'Fabricante X', categoryId: subcategory, commissionGroupId, pricingGroupId,
        priceFamilyId, kind: 'gift', unit: 'cx', fractionQuantity: 1.5, usesPmc: true, onlineSaleBlocked: true,
        ownNcm: '3004.90.99', ownCest: '1300100', taxOrigin: 0, price: 12.34, status: 'blocked',
      };
      const items = [await item(client, first, changes), await item(client, second, { price: 9.9 })];
      // Sem o estado da filial, produto que respeita PMC não aceita preço: a regra de sempre.
      expect(errorsOf(await save(client, items, 'Revisão'))).toEqual([[first, 'price', 'FA612']]);
      await setState(client);
      expect(await save(client, items, 'Revisão')).toEqual({ saved: 2, errors: [] });
      expect(await rowOf(client, first)).toMatchObject({
        name: 'TUDO MUDOU', manufacturer: 'FABRICANTE X', category_id: subcategory, commission_group_id: commissionGroupId,
        pricing_group_id: pricingGroupId, price_family_id: priceFamilyId, kind: 'gift', unit: 'CX', fraction_quantity: 1.5,
        uses_pmc: true, online_sale_blocked: true, own_ncm: '30049099', own_cest: '1300100', tax_origin: 0, price: 12.34,
        status: 'blocked',
      });
      expect((await rowOf(client, second)).price).toBe(9.9);
    }));

  it('vazio limpa fabricante, agrupamentos e dados fiscais', () =>
    inOwnerTransaction(async (client) => {
      const { subcategory } = await newSubcategory(client);
      const id = await create(client, {
        ownManufacturer: 'Some', categoryId: subcategory, priceFamilyId: await newGroup(client, 'price_family'),
      });
      await client.query('SELECT app.set_product_tax_info($1, $2)', [id, JSON.stringify({ taxOrigin: '1', ownNcm: '30049099' })]);
      const cleared = { ownManufacturer: null, categoryId: null, priceFamilyId: null, taxOrigin: null, ownNcm: null };
      expect(await save(client, [await item(client, id, cleared)])).toEqual({ saved: 1, errors: [] });
      expect(await rowOf(client, id)).toMatchObject({
        manufacturer: null, category_id: null, price_family_id: null, tax_origin: null, own_ncm: null,
      });
    }));

  it('erro no meio desfaz tudo e devolve todos os erros, por produto e campo', () =>
    inOwnerTransaction(async (client) => {
      const good = await create(client);
      const bad = await create(client);
      const other = await create(client);
      const linked = await create(client, { catalogProductId: await newCatalogProduct(client) });
      const before = await productOf(client, good);
      const result = await save(client, [
        await item(client, good, { displayName: 'Não pode ficar', price: 10 }),
        await item(client, bad, {
          displayName: '  ', categoryId: randomUUID(), pricingGroupId: randomUUID(), kind: 'nada', unit: 'ZZ', fractionQuantity: 0,
          ownNcm: '123', ownCest: '12', taxOrigin: 9, price: 0,
        }),
        await item(client, other, { fractionQuantity: 1.2345, price: 1.234, ownNcm: '30049099' }),
        await item(client, linked, { ownManufacturer: 'Outro' }),
      ]);
      expect(result.saved).toBe(0);
      const byField = (id) =>
        Object.fromEntries(result.errors.filter((e) => e.product_id === id).map((e) => [e.field, e.constraint ?? e.code]));
      expect(byField(good)).toEqual({});
      expect(byField(bad)).toEqual({
        displayName: 'product_display_name_check', categoryId: 'FA605', pricingGroupId: 'FA004', kind: 'product_kind_check',
        unit: 'product_unit_check', fractionQuantity: 'product_fraction_quantity_check', ownNcm: 'FA295', ownCest: 'FA393',
        taxOrigin: 'FA294', price: 'product_price_price_check',
      });
      expect(byField(other)).toEqual({ fractionQuantity: 'FA609', price: 'FA613' });
      expect(byField(linked)).toEqual({ ownManufacturer: 'FA392' });
      expect(await productOf(client, good)).toEqual(before);
      expect(await prices(client, good)).toEqual([]);
    }));

  it('produto alterado por outra pessoa é erro, e o preço e o status mudados também', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      const steady = await create(client);
      await setPrice(client, id, null, 10);
      const stale = await item(client, id, { displayName: 'Minha versão', price: 12, status: 'blocked' });
      await client.query("UPDATE product SET unit = 'CX' WHERE id = $1", [id]);
      await setPrice(client, id, null, 11);
      await client.query("SELECT app.set_product_status($1, true, NULL::uuid[], 'on_order', 'Outra pessoa')", [id]);
      const result = await save(client, [stale, await item(client, steady, { displayName: 'Também não' })], 'Motivo');
      expect(errorsOf(result)).toEqual([[id, null, 'FA390'], [id, 'price', 'FA390'], [id, 'status', 'FA390']]);
      expect((await productOf(client, steady)).display_name).toBe('PRODUTO PLANILHA');
      // Com a linha atualizada, a mesma mudança entra.
      expect(await save(client, [await item(client, id, stale.changes)], 'Motivo')).toEqual({ saved: 1, errors: [] });
    }));

  it('produto que não existe mais ou é de outro grupo volta como não encontrado', () =>
    inOwnerTransaction(async (client) => {
      const mine = await create(client);
      await setUser(client, b.admin.id);
      const foreign = await create(client);
      const foreignItem = await item(client, foreign, { displayName: 'Invadido', price: 1 });
      await setUser(client, a.admin.id);
      const result = await save(client, [foreignItem, await item(client, mine, { displayName: 'Meu' })]);
      expect(errorsOf(result)).toEqual([[foreign, null, 'FA006']]);
      expect((await productOf(client, foreign)).display_name).toBe('PRODUTO PLANILHA');
      expect((await productOf(client, mine)).display_name).toBe('PRODUTO PLANILHA');
    }));

  it('não aceita agrupamento de outro grupo', () =>
    inOwnerTransaction(async (client) => {
      const mine = await create(client);
      await setUser(client, b.admin.id);
      const family = await newGroup(client, 'price_family');
      const { subcategory } = await newSubcategory(client);
      await setUser(client, a.admin.id);
      const result = await save(client, [await item(client, mine, { priceFamilyId: family, categoryId: subcategory })]);
      expect(errorsOf(result).sort()).toEqual([[mine, 'categoryId', 'FA605'], [mine, 'priceFamilyId', 'FA004']]);
    }));

  it('agrupamento de outro tipo e categoria que não é subcategoria são recusados, como no cadastro', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      const commission = await newGroup(client, 'commission');
      const family = await newGroup(client, 'price_family');
      const { department } = await newSubcategory(client);
      const wrong = { priceFamilyId: commission, pricingGroupId: commission, commissionGroupId: family, categoryId: department };
      const result = await save(client, [await item(client, id, wrong)]);
      expect(result.saved).toBe(0);
      expect(result.errors.map((e) => e.field).sort()).toEqual(['categoryId', 'commissionGroupId', 'priceFamilyId', 'pricingGroupId']);
      // O cadastro comum recusa os mesmos valores, com os mesmos códigos.
      for (const [field, value] of Object.entries(wrong)) {
        const { code } = result.errors.find((e) => e.field === field);
        await fails(
          client,
          () => client.query('SELECT app.update_product($1, $2::jsonb)', [id, JSON.stringify({ displayName: 'Produto', [field]: value })]),
          code,
        );
      }
    }));

  it('tipo de produto já movimentado não muda, e a linha avisa que está travado', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      expect((await rowOf(client, id)).kind_locked).toBe(false);
      await adjust(client, id, a.branch1, 5);
      expect(await rowOf(client, id)).toMatchObject({ kind_locked: true, stock: 5 });
      expect(errorsOf(await save(client, [await item(client, id, { kind: 'gift' })]))).toEqual([[id, 'kind', 'FA690']]);
    }));

  it('cada coluna pede a permissão que já protege o campo', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      await setState(client);
      const payload = [await item(client, id, { displayName: 'Nome', ownNcm: '30049099', usesPmc: true, price: 5, status: 'blocked' })];
      const denied = async (codes, options) => {
        await setUser(client, a.admin.id);
        await setUser(client, (await userWith(client, codes, options)).id);
        const result = await save(client, payload, 'Motivo');
        expect(new Set(result.errors.map((e) => e.code))).toEqual(new Set(['FA002']));
        return result.errors.map((e) => e.field).sort();
      };
      const everything = ['displayName', 'ownNcm', 'price', 'status', 'usesPmc'];
      expect(await denied(['products.view'])).toEqual(everything);
      expect(await denied(['products.manage'])).toEqual(['price', 'status']);
      expect(await denied(['products.price'])).toEqual(['displayName', 'ownNcm', 'status']);
      expect(await denied(['products.status'])).toEqual(['displayName', 'ownNcm', 'price', 'usesPmc']);
      // A permissão numa filial só não vale para o que é da rede.
      expect(await denied(['products.manage', 'products.price', 'products.status'], { scope: a.branch1 })).toEqual(everything);
    }));

  it('preço: histórico com motivo, margem recalculada, vale para todas as filiais; o status da filial fica', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      await setPrice(client, id, null, 10);
      await setPrice(client, id, a.branch1.id, 8);
      await client.query('SELECT app.set_product_pricing($1, NULL, 50, 5, NULL)', [id]);
      await client.query("SELECT app.set_product_status($1, false, $2::uuid[], 'on_order', 'Própria')", [id, [a.branch2.id]]);
      expect(await save(client, [await item(client, id, { price: 20, status: 'blocked' })], 'Tabela nova')).toEqual({ saved: 1, errors: [] });

      const history = await prices(client, id);
      expect(history).toHaveLength(4);
      expect(history).toContainEqual({ branch_id: a.branch1.id, price: null, reason: 'TABELA NOVA', updated_by: a.admin.id });
      expect(history).toContainEqual({ branch_id: null, price: '20.00', reason: 'TABELA NOVA', updated_by: a.admin.id });
      const margins = (await client.query(
        'SELECT margin_percent::float AS m, reference_cost::float AS c FROM product_pricing WHERE product_id = $1 ORDER BY id', [id],
      )).rows;
      expect(margins).toEqual([{ m: 50, c: 5 }, { m: 75, c: 5 }]);

      const grid = (await client.query('SELECT * FROM app.product_branch_grid($1)', [id])).rows;
      const at = (branch) => grid.find((g) => g.branch_id === branch.id);
      expect(at(a.branch1)).toMatchObject({ exception_price: null, effective_price: '20.00', status: 'blocked', follows_network: true });
      expect(at(a.branch2)).toMatchObject({ exception_price: null, status: 'on_order', follows_network: false });
      const events = (await client.query(
        `SELECT e.old_status, e.new_status, e.reason FROM product_status_event e
           JOIN product_network_status n ON n.id = e.product_network_status_id WHERE n.product_id = $1`,
        [id],
      )).rows;
      expect(events).toHaveLength(1);
      expect(events[0]).toMatchObject({ old_status: 'active', new_status: 'blocked' });
      expect(events[0].reason.toUpperCase()).toBe('TABELA NOVA');
    }));

  it('preço acima do PMC é recusado; ligar "respeita PMC" na mesma linha já vale para o preço novo', () =>
    inOwnerTransaction(async (client) => {
      await setState(client);
      const id = await create(client);
      await client.query("SELECT app.add_product_pmc($1, 'PR', NULL, 15)", [id]);
      expect(errorsOf(await save(client, [await item(client, id, { usesPmc: true, price: 16 })]))).toEqual([[id, 'price', 'FA610']]);
      expect((await productOf(client, id)).uses_pmc).toBe(false);
      expect((await save(client, [await item(client, id, { usesPmc: true, price: 15 })])).saved).toBe(1);
    }));

  it('status exige motivo, e inativo só sai pela reativação', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      const blocked = [await item(client, id, { status: 'blocked' })];
      await fails(client, () => save(client, blocked, ' '), 'FA302');
      expect((await save(client, [await item(client, id, { status: 'inactive' })], 'Saiu de linha')).saved).toBe(1);
      expect(errorsOf(await save(client, [await item(client, id, { status: 'active' })], 'Voltou'))).toEqual([[id, 'status', 'FA359']]);
    }));

  it('marca o produto para descer ao PDV e registra quem mudou', async () => {
    // Cada mudança na sua transação: a marca guarda a transação em que o produto mudou.
    const client = await ownerPool.connect();
    const committed = async (fn) => {
      await client.query('BEGIN');
      try {
        await setUser(client, a.admin.id);
        const result = await fn();
        await client.query('COMMIT');
        return result;
      } catch (error) {
        await client.query('ROLLBACK');
        throw error;
      }
    };
    const mark = async (id) =>
      (await client.query("SELECT max(xid::text::bigint)::text AS x FROM sync_change WHERE entity = 'product' AND entity_id = $1", [id])).rows[0].x;
    try {
      const id = await committed(() => create(client));
      for (const changes of [{ displayName: tag() }, { ownCest: '1300100' }, { price: 7.5 }, { status: 'blocked' }]) {
        const before = await mark(id);
        expect((await committed(async () => save(client, [await item(client, id, changes)], 'Motivo'))).saved).toBe(1);
        expect(BigInt(await mark(id)) > BigInt(before), Object.keys(changes)[0]).toBe(true);
      }
      expect((await productOf(client, id)).updated_by).toBe(a.admin.id);
      // Gravação recusada não marca nada.
      const before = await mark(id);
      expect((await committed(async () => save(client, [await item(client, id, { displayName: 'X', unit: 'ZZ' })]))).saved).toBe(0);
      expect(await mark(id)).toBe(before);
    } finally {
      client.release();
    }
  });

  it('até 500 produtos por vez; pedido malformado é recusado inteiro', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client);
      const one = await item(client, id, { displayName: 'Um' });
      const many = (n) => Array.from({ length: n }, () => ({ ...one, id: randomUUID() }));
      await fails(client, () => save(client, many(501)), 'FA391');
      expect((await save(client, many(500))).errors).toHaveLength(500);
      await fails(client, () => save(client, []), 'FA005');
      await fails(client, () => save(client, [one, one]), 'FA005');
      await fails(client, () => save(client, [{ ...one, changes: {} }]), 'FA005');
      await fails(client, () => save(client, [{ ...one, version: null }]), 'FA005');
      await fails(client, () => save(client, [{ ...one, changes: { catalogProductId: null } }]), 'FA005');
      await fails(client, () => save(client, [{ ...one, changes: { price: 5 }, was: {} }]), 'FA005');
      await fails(client, () => save(client, [{ id, version: one.version, changes: { status: 'blocked' } }], 'Motivo'), 'FA005');
      await setUser(client, null);
      await fails(client, () => save(client, [one]), 'FA002');
    }));

  it('a API não chama as partes internas direto', () =>
    asUser(a.admin.id, async (client) => {
      await fails(client, () => client.query("SELECT app.update_product_fields(uuidv7(), '{}')"), '42501');
      await fails(client, () => client.query("SELECT app.try_product_sheet_step(uuidv7(), 'price', '{}', NULL)"), '42501');
    }));
});

describe('leitura', () => {
  let ids;
  let word;
  let tree;
  let foreign;

  beforeAll(async () => {
    word = tag();
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await setUser(client, b.admin.id);
      foreign = await create(client, { displayName: `${word} outro grupo` });
      await setUser(client, a.admin.id);
      tree = await newSubcategory(client);
      const one = await create(client, { displayName: `${word} um`, ownManufacturer: 'Ação Farma', categoryId: tree.subcategory });
      const two = await create(client, { displayName: `${word} dois`, kind: 'service' });
      const three = await create(client, { displayName: `${word} três`, catalogProductId: await newCatalogProduct(client) });
      ids = { one, two, three };
      await setPrice(client, one, null, 30);
      await setPrice(client, two, null, 5);
      await client.query("SELECT app.set_product_status($1, true, NULL::uuid[], 'inactive', 'Fora de linha')", [two]);
      await client.query('SELECT app.add_barcode($1, $2)', [one, JSON.stringify({ code: gtin() })]);
      await adjust(client, one, a.branch1, 4);
      await adjust(client, one, a.branch2, 4);
      await client.query('COMMIT');
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
  });

  const names = (page) => page.items.map((row) => row.name.replace(`${word} `, ''));
  const read = (filters, options) => asUser(a.admin.id, (client) => sheet(client, { q: word, ...filters }, options));

  it('traz os produtos do grupo, inclusive os inativos, com total e páginas', async () => {
    const page = await read({});
    expect(page.total).toBe(3);
    expect(names(page)).toEqual(['DOIS', 'TRÊS', 'UM']);
    expect(page.items.map((row) => row.id)).not.toContain(foreign);
    const second = await read({}, { offset: 1, limit: 1 });
    expect([second.total, second.offset, names(second)]).toEqual([3, 1, ['TRÊS']]);
    expect(await read({}, { offset: 10 })).toMatchObject({ total: 3, items: [] });
  });

  it('linha: código principal com a quantidade, estoque, trava e o que vem do Catálogo', async () => {
    const { items } = await read({});
    const row = (id) => items.find((r) => r.id === id);
    expect(row(ids.one)).toMatchObject({
      barcode_count: 2, stock: 8, price: 30, status: 'active', linked: false, kind_locked: true, manufacturer: 'AÇÃO FARMA',
    });
    expect(row(ids.one).barcode).toMatch(/^\d{13}$/);
    expect(row(ids.three)).toMatchObject({ linked: true, catalog_ncm: '30049099', own_ncm: null, price: null, stock: 0 });
  });

  it('filtros, com vazio para achar o que falta', async () => {
    expect(names(await read({ manufacturer: 'acao farma' }))).toEqual(['UM']);
    expect(names(await read({ manufacturer: null }))).toEqual(['DOIS']);
    expect(names(await read({ department: tree.department }))).toEqual(['UM']);
    expect(names(await read({ department: null }))).toEqual(['DOIS', 'TRÊS']);
    expect(names(await read({ kind: 'service' }))).toEqual(['DOIS']);
    expect(names(await read({ status: 'inactive' }))).toEqual(['DOIS']);
    expect(names(await read({ status: 'active', department: null }))).toEqual(['TRÊS']);
  });

  it('filtro pela árvore: departamento, categoria ou subcategoria', async () => {
    expect(names(await read({ department: tree.category }))).toEqual(['UM']);
    expect(names(await read({ department: tree.subcategory }))).toEqual(['UM']);
    expect(names(await read({ department: randomUUID() }))).toEqual([]);
  });

  it('filtro pela curva ABC, só das filiais que a pessoa vê', async () => {
    await ownerPool.query(
      `INSERT INTO product_abc (economic_group_id, branch_id, product_id, curve, quantity, working_days, monthly_average, calculated_at)
       VALUES ($1, $2, $4, 'A', 1, 30, 1, now()), ($1, $3, $4, 'C', 1, 30, 1, now()), ($1, $3, $5, 'B', 1, 30, 1, now())`,
      [a.group.id, a.branch1.id, a.branch2.id, ids.one, ids.two],
    );
    const seen = async (curve, user = a.admin) =>
      names(await asUser(user.id, (client) => sheet(client, { q: word, curve })));
    expect(await seen('A')).toEqual(['UM']);
    expect(await seen('C')).toEqual(['UM']);
    expect(await seen('B')).toEqual(['DOIS']);
    expect(await seen('D')).toEqual([]);
    expect(await seen('none')).toEqual(['TRÊS']);
    // Só a filial 1: a curva da filial 2 não existe para ela.
    const viewer = await userWith(ownerPool, ['products.view', 'stock.view'], { scope: a.branch1 });
    expect(await seen('C', viewer)).toEqual([]);
    expect(await seen('none', viewer)).toEqual(['DOIS', 'TRÊS']);
  });

  it('com a filial escolhida, o estoque e a curva são só os dela', async () => {
    const one = async (filters, options) => (await read(filters, options)).items.find((r) => r.id === ids.one);
    expect((await one({ branch: a.branch1.id })).stock).toBe(4);
    expect((await one({})).stock).toBe(8);
    expect(names(await read({ branch: a.branch1.id, curve: 'C' }))).toEqual([]);
    expect(names(await read({ branch: a.branch2.id, curve: 'C' }))).toEqual(['UM']);
    expect(names(await read({ branch: a.branch1.id, curve: 'none' }))).toEqual(['DOIS', 'TRÊS']);
    // Filial que a pessoa não vê: sem estoque.
    const viewer = await userWith(ownerPool, ['products.view', 'stock.view'], { scope: a.branch1 });
    const page = await asUser(viewer.id, (client) => sheet(client, { q: word, branch: a.branch2.id }));
    expect(page.items.find((r) => r.id === ids.one).stock).toBeNull();
  });

  it('filtro pelos períodos do cadastro e da atualização, no dia de Brasília', () =>
    inOwnerTransaction(async (client) => {
      const id = await create(client, { displayName: `${word} datado` });
      // Desfeito com a transação.
      await client.query('SET CONSTRAINTS ALL IMMEDIATE');
      await client.query('ALTER TABLE product DISABLE TRIGGER USER');
      // 23:30 do dia 10 em Brasília já é dia 11 no horário universal.
      await client.query("UPDATE product SET created_at = '2020-03-11T02:30:00Z', updated_at = '2021-05-20T12:00:00Z' WHERE id = $1", [id]);
      const found = async (filters) => names(await sheet(client, { q: word, ...filters })).includes('DATADO');
      expect(await found({ created_from: '2020-03-10', created_to: '2020-03-10' })).toBe(true);
      expect(await found({ created_from: '2020-03-11' })).toBe(false);
      expect(await found({ created_to: '2020-03-09' })).toBe(false);
      expect(await found({ updated_from: '2021-05-20', updated_to: '2021-05-20' })).toBe(true);
      expect(await found({ updated_from: '2021-05-21' })).toBe(false);
      expect(await found({ updated_to: '2021-05-19' })).toBe(false);
    }));

  it('busca pelo código, pelo código de barras e pelo fabricante do Catálogo', () =>
    asUser(a.admin.id, async (client) => {
      const row = await rowOf(client, ids.one);
      const found = async (q) => (await sheet(client, { q })).items.map((r) => r.id);
      expect(await found(row.barcode)).toEqual([ids.one]);
      expect(await found(String(row.code))).toContain(ids.one);
      expect(await found((await rowOf(client, ids.three)).manufacturer)).toEqual([ids.three]);
    }));

  it('ordena pelas colunas, nos dois sentidos, com o vazio no fim', async () => {
    expect(names(await read({}, { desc: true }))).toEqual(['UM', 'TRÊS', 'DOIS']);
    expect(names(await read({}, { sort: 'price' }))).toEqual(['DOIS', 'UM', 'TRÊS']);
    expect(names(await read({}, { sort: 'price', desc: true }))).toEqual(['UM', 'DOIS', 'TRÊS']);
    expect(names(await read({}, { sort: 'code' }))).toEqual(['UM', 'DOIS', 'TRÊS']);
    expect(names(await read({}, { sort: 'manufacturer' }))).toEqual(['UM', 'TRÊS', 'DOIS']);
  });

  it('ordena por qualquer coluna, pelo que a célula mostra', async () => {
    expect(names(await read({}, { sort: 'stock', desc: true }))[0]).toBe('UM');
    // Produto para revenda antes de Serviço, como na lista da tela.
    expect(names(await read({}, { sort: 'kind' }))).toEqual(['TRÊS', 'UM', 'DOIS']);
    // O NCM do Catálogo conta; quem não tem fica no fim.
    expect(names(await read({}, { sort: 'ncm' }))[0]).toBe('TRÊS');
    for (const sort of ['barcode', 'unit', 'price_family', 'pricing_group', 'commission_group', 'purchase_group', 'cest', 'fraction', 'weight', 'pmc', 'online', 'origin']) {
      expect((await read({}, { sort })).items, sort).toHaveLength(3);
    }
  });

  it('a ordem pelo estoque não revela nada a quem não vê estoque', async () => {
    const viewer = await userWith(ownerPool, ['products.view']);
    for (const desc of [false, true]) {
      const page = await asUser(viewer.id, (client) => sheet(client, { q: word }, { sort: 'stock', desc }));
      expect(names(page)).toEqual(['DOIS', 'TRÊS', 'UM']);
    }
  });

  it('estoque só para quem vê, e só das filiais que vê; sem ver produtos, nada', async () => {
    // Pela conexão da API, que passa pela RLS (o dono das tabelas não passa).
    const viewer = await userWith(ownerPool, ['products.view']);
    const stock = await userWith(ownerPool, ['products.view', 'stock.view']);
    const nobody = await userWith(ownerPool, ['terminals.view']);
    const seen = (user) =>
      asUser(user.id, async (client) => (await sheet(client, { q: word })).items.find((r) => r.id === ids.one)?.stock);
    expect(await seen(viewer)).toBeNull();
    expect(await seen(stock)).toBe(4);
    expect(await seen(nobody)).toBeUndefined();
  });

  it('opções: o que a pessoa altera na rede e os fabricantes do grupo', () =>
    inOwnerTransaction(async (client) => {
      const options = async () => (await client.query('SELECT app.product_sheet_options() AS o')).rows[0].o;
      expect((await options()).can).toEqual({ manage: true, price: true, status: true, stock: true, sales: true });
      expect((await options()).manufacturers).toContain('AÇÃO FARMA');
      expect((await options()).branches.map((x) => x.id)).toEqual(expect.arrayContaining([a.branch1.id, a.branch2.id]));
      expect((await options()).branches.map((x) => x.id)).not.toContain(b.branch1.id);
      const limited = await userWith(client, ['products.view', 'products.manage', 'products.price'], { scope: a.branch1 });
      await setUser(client, limited.id);
      expect((await options()).can).toEqual({ manage: false, price: false, status: false, stock: false, sales: false });
    }));

  // Por último: a venda importada também dá preço ao produto que não tem.
  it('vendas no período: vendido, não vendido, por filial, e só para quem vê vendas', async () => {
    const sell = async (branch, product, quantity, at) => {
      const { rows: [upload] } = await ownerPool.query(
        "INSERT INTO document_import (economic_group_id, file_name, size_bytes, received_bytes, status, created_by) VALUES ($1, 'planilha.zip', 1, 1, 'done', $2) RETURNING id",
        [a.group.id, a.admin.id],
      );
      const { rows: [note] } = await ownerPool.query(
        `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml)
         VALUES ($1, $2, $3, $4, '65', 1, $5, $6, 10, 0, 10, 0, $7) RETURNING id`,
        [a.group.id, branch.id, upload.id, Array.from({ length: 44 }, () => randomInt(10)).join(''), randomInt(1, 1e6), at, `<nfeProc versao="4.00">${'<x/>'.repeat(40)}</nfeProc>`],
      );
      await ownerPool.query(
        'INSERT INTO imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total) VALUES ($1, $2, 1, $3, $4, 5, 0, 5)',
        [a.group.id, note.id, product, quantity],
      );
    };
    // 23:30 do dia 10 em Brasília.
    await sell(a.branch1, ids.one, 3, '2020-03-11T02:30:00Z');
    await sell(a.branch2, ids.one, 2, '2020-03-12T15:00:00Z');
    await sell(a.branch2, ids.three, 7, '2020-03-12T15:00:00Z');
    const march = { sold_from: '2020-03-01', sold_to: '2020-03-31' };
    const page = await read(march, { sort: 'sold', desc: true });
    expect(page.items.map((r) => [r.id, r.sold])).toEqual([[ids.three, 7], [ids.one, 5]]);
    expect(names(await read({ ...march, unsold: true }))).toEqual(['DOIS']);
    expect((await read({ ...march, branch: a.branch1.id })).items.map((r) => [r.id, r.sold])).toEqual([[ids.one, 3]]);
    expect((await read({ sold_from: '2020-03-10', sold_to: '2020-03-10' })).items.map((r) => r.sold)).toEqual([3]);
    expect((await read({ sold_from: '2020-03-11', sold_to: '2020-03-11' })).total).toBe(0);
    expect((await read({ sold_from: '2020-03-12' })).total).toBe(2);
    expect((await read({})).items[0]).not.toHaveProperty('sold');

    const blind = await userWith(ownerPool, ['products.view']);
    await expect(asUser(blind.id, (client) => sheet(client, { q: word, ...march }))).rejects.toMatchObject({ code: 'FA002' });
    const local = await userWith(ownerPool, ['products.view', 'sales.view'], { scope: a.branch1 });
    const seen = await asUser(local.id, (client) => sheet(client, { q: word, ...march }));
    expect(seen.items.map((r) => [r.id, r.sold])).toEqual([[ids.one, 3]]);
  });
});
