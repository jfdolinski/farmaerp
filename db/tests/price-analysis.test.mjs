import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Análise de preço: só produto de revenda com estoque na filial, custo só para quem vê o custo.

let a;
let other;
let ids;

async function analysis(user, branch = null) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    const { rows } = await client.query('SELECT app.price_analysis($1) AS r', [branch?.id ?? null]);
    await client.query('COMMIT');
    return rows[0].r;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}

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

beforeAll(async () => {
  ({ a } = await createFixtures());
  ({ a: other } = await createFixtures());
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    ids = {};
    for (const [key, name] of [['sold', 'Análise com estoque'], ['empty', 'Análise zerado'], ['negative', 'Análise negativo'], ['elsewhere', 'Análise de outra filial']]) {
      ids[key] = (await client.query('INSERT INTO product (economic_group_id, display_name) VALUES ($1, $2) RETURNING id', [a.group.id, name])).rows[0].id;
      await client.query('INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary, is_internal) VALUES ($1, $2, $3, true, false)',
        [a.group.id, ids[key], ean(`789${String(randomInt(1e9)).padStart(9, '0')}`)]);
    }
    await client.query('COMMIT');
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
  const balance = (branch, product, quantity) => ownerPool.query(
    'INSERT INTO stock_balance (economic_group_id, branch_id, product_id, quantity) VALUES ($1, $2, $3, $4)', [a.group.id, branch.id, product, quantity]);
  await balance(a.branch1, ids.sold, 7);
  await balance(a.branch1, ids.empty, 0);
  await balance(a.branch1, ids.negative, -2);
  await balance(a.branch2, ids.elsewhere, 4);
  await ownerPool.query('INSERT INTO product_price (economic_group_id, product_id, price) VALUES ($1, $2, 19.9)', [a.group.id, ids.sold]);
});
afterAll(closePools);

describe('análise de preço', () => {
  it('só os produtos com saldo na filial escolhida, com o preço', async () => {
    const first = await analysis(a.admin, a.branch1);
    const mine = first.rows.filter((row) => Object.values(ids).includes(row.id));
    expect(mine.map((row) => row.id)).toEqual([ids.sold]);
    expect(mine[0]).toMatchObject({ name: expect.stringMatching(/an[aá]lise com estoque/i), stock: 7, price: 19.9, cost: null, margin: null, curve: null });
    expect(mine[0].barcode).toMatch(/^789\d{10}$/);
    expect(first).toMatchObject({ branch_id: a.branch1.id, can_see_cost: true });
    expect(first.branches.map((b) => b.id).sort()).toEqual((await ownerPool.query(
      "SELECT b.id FROM branch b JOIN company c ON c.id = b.company_id WHERE c.economic_group_id = $1 AND b.deleted_at IS NULL", [a.group.id],
    )).rows.map((b) => b.id).sort());
    const second = await analysis(a.admin, a.branch2);
    expect(second.rows.map((row) => row.id)).toContain(ids.elsewhere);
    expect(second.rows.map((row) => row.id)).not.toContain(ids.sold);
  });

  it('sem filial, a primeira da pessoa; sem ver compras, o custo não vem', async () => {
    const viewer = await userAt(['products.competitor_prices'], a.branch1);
    const mine = await analysis(viewer);
    expect(mine).toMatchObject({ branch_id: a.branch1.id, can_see_cost: false, branches: [{ id: a.branch1.id }] });
    expect(mine.rows.find((row) => row.id === ids.sold)).toMatchObject({ stock: 7, price: 19.9, cost: null, margin: null });
    const buyer = await userAt(['products.competitor_prices', 'purchases.view'], a.branch1);
    expect((await analysis(buyer)).can_see_cost).toBe(true);
  });

  it('sem a permissão, em outra filial ou em outro grupo, recusa', async () => {
    await expect(analysis(await userAt(['products.view', 'stock.view'], a.branch1))).rejects.toSatisfy(hasCode('FA002'));
    const viewer = await userAt(['products.competitor_prices'], a.branch1);
    await expect(analysis(viewer, a.branch2)).rejects.toSatisfy(hasCode('FA002'));
    await expect(analysis(other.admin, a.branch1)).rejects.toSatisfy(hasCode('FA002'));
  });
});
