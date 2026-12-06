import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Preços da concorrência: o banco diz o que procurar no Catálogo, com qual chave e de qual cidade.

let a;
let other;
let product;
let linked;
let externalId;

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
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asTerminal = (terminal, sql, params) => run((c) => setTerminal(c, terminal.id), sql, params);
const lookup = (user, productIds, branchId = null) =>
  asUser(user, 'SELECT * FROM app.competitor_price_lookup($1::uuid[], $2)', [productIds, branchId]);
const pdvLookup = (terminal, operator, productId) =>
  asTerminal(terminal, 'SELECT * FROM app.pdv_competitor_price_lookup($1, $2)', [operator?.id ?? null, productId]);

/** EAN-13 com o dígito certo. */
const ean = (base) => base + String((10 - ([...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0) % 10)) % 10);

async function userAt(codes, branch) {
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Perfil ${randomInt(1e9)}`])).rows[0].id;
  await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role, codes]);
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Usuário ${randomInt(1e9)}`])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [user.id, role]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  return user;
}
const setKey = (branch) =>
  asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [branch.id, randomBytes(48), 'cat_abc12']);

beforeAll(async () => {
  ({ a } = await createFixtures());
  ({ a: other } = await createFixtures());
  await ownerPool.query("UPDATE branch SET city = 'Curitiba', state = 'PR' WHERE id = $1", [a.branch1.id]);
  await ownerPool.query("UPDATE branch SET city = 'Londrina', state = 'PR' WHERE id = $1", [a.branch2.id]);
  // Produto e códigos na mesma transação (o código principal é conferido no fim dela).
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    product = (await client.query('INSERT INTO product (economic_group_id, display_name) VALUES ($1, $2) RETURNING id', [a.group.id, 'Xarope de teste'])).rows[0].id;
    const code = (prefix) => ean(prefix + String(randomInt(1e9)).padStart(9, '0'));
    await client.query(
      `INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary, is_internal) VALUES
         ($1, $2, $3, false, false), ($1, $2, $4, true, false), ($1, $2, $5, false, true)`,
      [a.group.id, product, code('789'), code('789'), code('200')],
    );
    externalId = String(randomInt(1e6, 1e7));
    const item = (await client.query(
      `INSERT INTO catalog_product (source_key, name) VALUES ($1, 'Analgésico do Catálogo') RETURNING id`, [`catalogo:${externalId}`],
    )).rows[0].id;
    linked = (await client.query(
      'INSERT INTO product (economic_group_id, display_name, catalog_product_id) VALUES ($1, $2, $3) RETURNING id', [a.group.id, 'Analgésico', item],
    )).rows[0].id;
    // Só o código da loja: não vai ao Catálogo.
    await client.query(
      'INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary, is_internal) VALUES ($1, $2, $3, true, true)',
      [a.group.id, linked, code('200')],
    );
    await client.query('COMMIT');
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
});
afterAll(closePools);

describe('preços da concorrência', () => {
  it('a permissão nova não vem dada a nenhum perfil comum', async () => {
    const { rows } = await ownerPool.query(
      `SELECT r.name FROM role_permission rp JOIN role r ON r.id = rp.role_id JOIN permission p ON p.id = rp.permission_id
        WHERE p.code = 'products.competitor_prices' AND rp.deleted_at IS NULL`,
    );
    expect(rows).toEqual([]);
  });

  it('sem a permissão, recusa; sem chave em nenhuma filial, nada', async () => {
    await expect(lookup(a.oneBranchUser, [product])).rejects.toSatisfy(hasCode('FA002'));
    expect(await lookup(a.admin, [product])).toEqual([]);
  });

  it('com a chave: o número do item vinculado e os códigos (sem os da loja, principal primeiro), na ordem pedida', async () => {
    await setKey(a.branch1);
    const viewer = await userAt(['products.competitor_prices'], a.branch1);
    const [row] = await lookup(viewer, [linked, product, other.branch1.id]);
    expect(row).toMatchObject({ key_branch_id: a.branch1.id, city: 'Curitiba', state: 'PR' });
    expect(Buffer.isBuffer(row.encrypted_key)).toBe(true);
    const barcodes = (await ownerPool.query(
      'SELECT code FROM product_barcode WHERE product_id = $1 AND NOT is_internal ORDER BY is_primary DESC, created_at, id', [product],
    )).rows.map((r) => r.code);
    expect(row.items).toEqual([
      { product_id: linked, external_id: externalId, barcodes: [] },
      { product_id: product, external_id: null, barcodes },
    ]);
  });

  it('a cidade é a da filial pedida, se o usuário trabalha nela', async () => {
    expect((await lookup(a.admin, [product], a.branch2.id))[0]).toMatchObject({ key_branch_id: a.branch1.id, city: 'Londrina' });
    const viewer = await userAt(['products.competitor_prices'], a.branch1);
    expect((await lookup(viewer, [product], a.branch2.id))[0].city).toBe('Curitiba');
  });

  it('produto de outro grupo não aparece; lista vazia ou grande é recusada', async () => {
    expect((await lookup(other.admin, [product]))).toEqual([]);
    await expect(lookup(a.admin, [])).rejects.toSatisfy(hasCode('FA005'));
    await expect(lookup(a.admin, Array.from({ length: 201 }, () => product))).rejects.toSatisfy(hasCode('FA005'));
  });

  it('no PDV: só o operador com a permissão na filial do terminal; chave e cidade da filial do terminal', async () => {
    const cashier = await userAt([], a.branch2);
    await expect(pdvLookup(a.terminal2, cashier, product)).rejects.toSatisfy(hasCode('FA002'));
    await expect(pdvLookup(a.terminal2, null, product)).rejects.toSatisfy(hasCode('FA002'));
    await expect(pdvLookup(a.terminal2, other.admin, product)).rejects.toSatisfy(hasCode('FA002'));
    const viewer = await userAt(['products.competitor_prices'], a.branch2);
    // A filial do terminal sem chave: nada (a chave de outra filial não serve).
    expect(await pdvLookup(a.terminal2, viewer, product)).toEqual([]);
    await setKey(a.branch2);
    const [row] = await pdvLookup(a.terminal2, viewer, product);
    expect(row).toMatchObject({ key_branch_id: a.branch2.id, city: 'Londrina', state: 'PR' });
    expect(row.items).toHaveLength(1);
  });
});
