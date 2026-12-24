import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Grupo de compra: responsável obrigatório, cadastro do produto, planilha, mesclagem e sugestão.

let a;
let b;
const tag = () => randomBytes(4).toString('hex').toUpperCase();
async function run(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return Object.values(rows[0] ?? {})[0];
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const save = (id, name, responsible, user = a.admin) => run(user, 'SELECT app.save_purchase_group($1, $2, $3)', [id, name, responsible]);
const person = async (name = `Pessoa ${tag()}`, extra = {}) => {
  const { rows: [row] } = await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name, is_active) VALUES ($1, $2, $3) RETURNING *', [a.group.id, name, extra.active ?? true]);
  return row;
};
const create = (data = {}, user = a.admin) => run(user, 'SELECT app.create_product($1::jsonb)', [JSON.stringify({
  displayName: `Produto ${tag()}`, barcode: String(randomInt(1e8, 1e9)), barcodeIsInternal: true, ...data })]);
const productRow = async (id) => (await ownerPool.query('SELECT * FROM product WHERE id = $1', [id])).rows[0];
const people = (user = a.admin) => run(user, 'SELECT app.purchase_group_people()');

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('grupo de compra', () => {
  it('só grava com um usuário ativo da mesma rede', async () => {
    const ana = await person();
    const inactive = await person(undefined, { active: false });
    const support = await person();
    await ownerPool.query('UPDATE user_account SET platform_user_id = $2 WHERE id = $1', [support.id, b.admin.id]);
    for (const wrong of [null, inactive.id, support.id, b.admin.id]) {
      await expect(save(null, `G ${tag()}`, wrong)).rejects.toSatisfy(hasCode('FA413'));
    }
    const name = `G ${tag()}`;
    const id = await save(null, name, ana.id);
    await expect(save(id, name, null)).rejects.toSatisfy(hasCode('FA413'));
    await expect(save(null, name, ana.id)).rejects.toSatisfy(hasCode('FA215'));
    // Pelo caminho dos outros grupos também não nasce sem responsável, e os outros não têm um.
    await expect(run(a.admin, "SELECT app.create_product_group('purchase', $1)", [`G ${tag()}`])).rejects.toSatisfy(hasCode('FA413'));
    // Outra rede não altera nem usa.
    await expect(save(id, name, b.admin.id, b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(create({ purchaseGroupId: id }, b.admin)).rejects.toSatisfy(hasCode('FA004'));
    await expect(save(null, name, ana.id, a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('responsável desativado: o grupo continua valendo, marcado como inativo', async () => {
    const leo = await person();
    const id = await save(null, `G ${tag()}`, leo.id);
    expect((await people()).people).toContainEqual({ id: leo.id, name: leo.name });
    await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [leo.id]);
    const after = await people();
    expect(after.people.map((row) => row.id)).not.toContain(leo.id);
    expect(after.responsibles).toContainEqual({ groupId: id, userId: leo.id, name: leo.name, active: false });
    expect((await productRow(await create({ purchaseGroupId: id }))).purchase_group_id).toBe(id);
    // Outra rede e quem não vê produtos não recebem nada.
    expect((await people(b.admin)).responsibles).toEqual([]);
    expect(await people(a.oneBranchUser)).toEqual({ responsibles: [], people: [] });
  });

  it('cadastro, clone, planilha e exclusão', async () => {
    const id = await save(null, `G ${tag()}`, a.admin.id);
    const other = await save(null, `G ${tag()}`, a.admin.id);
    const pricing = await run(a.admin, "SELECT app.create_product_group('pricing', $1)", [`G ${tag()}`]);
    await expect(create({ purchaseGroupId: pricing })).rejects.toSatisfy(hasCode('FA004'));
    const product = await create({ purchaseGroupId: id });
    const update = (data) => run(a.admin, 'SELECT app.update_product($1, $2::jsonb)', [product, JSON.stringify({ displayName: `Produto ${tag()}`, ...data })]);
    // Quem não conhece o campo não apaga o grupo; vazio apaga.
    await update({});
    expect((await productRow(product)).purchase_group_id).toBe(id);
    await update({ purchaseGroupId: null });
    expect((await productRow(product)).purchase_group_id).toBeNull();
    const sheet = async (purchaseGroupId) => run(a.admin, 'SELECT app.save_product_sheet($1::jsonb, NULL)', [
      JSON.stringify([{ id: product, version: (await productRow(product)).version, changes: { purchaseGroupId } }])]);
    expect(await sheet(id)).toEqual({ saved: 1, errors: [] });
    expect((await sheet(pricing)).errors).toEqual([expect.objectContaining({ field: 'purchaseGroupId', code: 'FA004' })]);
    const [line] = await run(a.admin, 'SELECT app.product_sheet_rows($1)', [[product]]);
    expect(line.purchase_group_id).toBe(id);
    await run(a.admin, 'SELECT app.clone_product($1, $2::jsonb)', [product, JSON.stringify({ displayName: `Clone ${tag()}` })]);
    const { rows: [clone] } = await ownerPool.query('SELECT purchase_group_id FROM product WHERE cloned_from_id = $1', [product]);
    expect(clone.purchase_group_id).toBe(id);
    await expect(run(a.admin, 'SELECT app.delete_product_group($1)', [id])).rejects.toSatisfy(hasCode('FA105'));
    // Mesclar: os produtos passam para o que fica, com o responsável dele.
    expect(await run(a.admin, "SELECT app.registry_merge_options('purchase')")).toContainEqual(expect.objectContaining({ id, uses: 2 }));
    expect(await run(a.admin, "SELECT app.merge_registries('purchase', $1, $2)", [other, [id]])).toMatchObject({ products: 2 });
    expect((await productRow(product)).purchase_group_id).toBe(other);
  });

  it('sugestão de compra: filtro, caixa com o responsável e combinações', async () => {
    const eva = await person();
    const id = await save(null, `G ${tag()}`, eva.id);
    const product = await create({ purchaseGroupId: id });
    const list = await run(a.admin, 'SELECT app.purchase_suggestion_list($1::jsonb)', [JSON.stringify({ branches: [a.branch1.id], basis: 'all', purchaseGroups: [id] })]);
    expect(list.lines.map((line) => [line.productId, line.purchaseGroupId])).toEqual([[product, id]]);
    const { purchaseGroups, combos } = await run(a.admin, 'SELECT app.purchase_suggestion_options()');
    const position = purchaseGroups.findIndex((row) => row.id === id);
    expect(purchaseGroups[position]).toMatchObject({ products: 1, responsible: eva.name, responsibleActive: true });
    expect(combos.filter((combo) => combo[8] === position).map((combo) => combo[0])).toEqual([1]);
    // Produto sem grupo de compra: vazio na combinação.
    await create();
    expect((await run(a.admin, 'SELECT app.purchase_suggestion_options()')).combos.some((combo) => combo[8] === null)).toBe(true);
  });
});
