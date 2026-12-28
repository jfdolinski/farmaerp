import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser, uuidV4 } from './helpers.mjs';

// Produto vendido por peso (0358): a marca só no KG, a descida ao PDV com a subcategoria e a imagem, e os
// descontos por quantidade, que não valem para ele.

let a;
let b;
let subcategory;

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const tag = () => `T${randomInt(1e9)}`;

async function run(prepare, sql, params) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await prepare(client);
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
const asAdmin = (sql, params = [], fixture = a) => run((client) => setUser(client, fixture.admin.id), sql, params);
const atTerminal = (terminal, sql, params = []) => run((client) => setTerminal(client, terminal.id), sql, params);

const create = async (data = {}, fixture = a) =>
  (await asAdmin('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Fruta ${tag()}`, barcode: gtin(), ...data })], fixture))[0].id;
const byWeight = (data = {}) => create({ unit: 'KG', soldByWeight: true, categoryId: subcategory, ...data });
const flag = async (id) => (await ownerPool.query('SELECT sold_by_weight FROM product WHERE id = $1', [id])).rows[0].sold_by_weight;
const down = async (id) =>
  (await ownerPool.query('SELECT data FROM app.pdv_product_data($1, ARRAY[$2]::uuid[])', [a.branch1.id, id])).rows[0].data;
/** Transação da última marca de descida do produto (muda quando ele vai descer de novo). */
const mark = async (id) =>
  (await ownerPool.query(`SELECT xid::text FROM sync_change WHERE entity = 'product' AND entity_id = $1 AND branch_id IS NULL`, [id])).rows[0].xid;

const WEBP = Buffer.concat([Buffer.from('RIFF'), Buffer.from([4, 0, 0, 0]), Buffer.from('WEBPteste')]);
async function catalogItem(images = 1) {
  const { rows: [item] } = await ownerPool.query('INSERT INTO catalog_product (source_key, name) VALUES ($1, $2) RETURNING id', [`dev-${uuidV4()}`, 'Fruta do Catálogo']);
  const ids = [];
  for (let i = 0; i < images; i += 1) ids.push(await addImage(item.id, i + 1));
  return { id: item.id, images: ids };
}
async function addImage(item, order) {
  const sha = Array.from({ length: 64 }, () => randomInt(16).toString(16)).join('');
  return (await ownerPool.query(
    `INSERT INTO catalog_product_image (catalog_product_id, sort_order, is_main, sha256, width, height, full_webp, thumb_webp)
     VALUES ($1, $2, $3, $4, 10, 10, $5, $5) RETURNING id`, [item, order, order === 1, sha, WEBP],
  )).rows[0].id;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const level = async (n, parent, name) => (await ownerPool.query(
    'INSERT INTO product_category (economic_group_id, level, parent_id, name) VALUES ($1, $2, $3, $4) RETURNING id', [a.group.id, n, parent, name],
  )).rows[0].id;
  subcategory = await level(3, await level(2, await level(1, null, `HORTI ${tag()}`), 'FRESCOS'), 'FRUTAS');
});
afterAll(closePools);

describe('cadastro', () => {
  it('só na unidade KG; quem não manda a marca não a apaga', async () => {
    const id = await byWeight();
    expect(await flag(id)).toBe(true);
    expect(await flag(await create({ unit: 'KG' }))).toBe(false);
    await expect(create({ soldByWeight: true })).rejects.toSatisfy(hasCode('FA445'));
    const update = (data) => asAdmin('SELECT app.update_product($1, $2::jsonb)', [id, JSON.stringify({ displayName: 'Banana', ...data })]);
    await update({});
    expect(await flag(id)).toBe(true);
    await expect(update({ unit: 'UN' })).rejects.toSatisfy(hasCode('FA445'));
    await update({ unit: 'UN', soldByWeight: false });
    expect(await flag(id)).toBe(false);
  });

  it('o clone leva a marca; na planilha, a marca e a unidade entram juntas', async () => {
    const id = await byWeight();
    const clone = (await asAdmin('SELECT app.clone_product($1, $2::jsonb) AS r', [id, JSON.stringify({ displayName: `Clone ${tag()}` })]))[0].r;
    expect(await flag(clone.id)).toBe(true);
    const other = await create();
    const save = async (changes) => {
      const row = (await asAdmin('SELECT app.product_sheet_rows($1::uuid[]) AS r', [[other]]))[0].r[0];
      return (await asAdmin('SELECT app.save_product_sheet($1::jsonb, NULL) AS r', [
        JSON.stringify([{ id: other, version: String(row.version), changes, was: { price: row.price, status: row.status } }]),
      ]))[0].r;
    };
    expect((await save({ soldByWeight: true })).errors).toEqual([expect.objectContaining({ product_id: other, field: 'soldByWeight', code: 'FA445' })]);
    expect(await save({ soldByWeight: true, unit: 'KG' })).toEqual({ saved: 1, errors: [] });
    expect((await asAdmin('SELECT app.product_sheet_rows($1::uuid[]) AS r', [[other]]))[0].r[0]).toMatchObject({ unit: 'KG', sold_by_weight: true });
  });
});

describe('descida ao PDV', () => {
  it('leva a subcategoria e a imagem principal; os outros produtos descem como antes', async () => {
    const item = await catalogItem(2);
    const id = await byWeight({ catalogProductId: item.id });
    const data = await down(id);
    expect(data).toMatchObject({ unit: 'KG', sold_by_weight: true, subcategory: 'FRUTAS', image_id: item.images[0] });
    expect(data.discount_subject).toMatchObject({ id, subcategory_id: subcategory, sold_by_weight: true });
    expect(await down(await byWeight({ categoryId: null }))).toMatchObject({ sold_by_weight: true, subcategory: null, image_id: null });
    const common = await down(await create());
    for (const key of ['sold_by_weight', 'subcategory', 'image_id']) expect(common).not.toHaveProperty(key);
    expect(common.discount_subject).not.toHaveProperty('sold_by_weight');
  });

  it('imagem que chega depois e subcategoria renomeada fazem o produto descer de novo', async () => {
    const item = await catalogItem(0);
    const id = await byWeight({ catalogProductId: item.id });
    const first = await mark(id);
    const image = await addImage(item.id, 1);
    const second = await mark(id);
    expect(second).not.toBe(first);
    expect((await down(id)).image_id).toBe(image);
    await ownerPool.query("UPDATE product_category SET name = 'FRUTAS E SUCOS' WHERE id = $1", [subcategory]);
    expect(await mark(id)).not.toBe(second);
    expect((await down(id)).subcategory).toBe('FRUTAS E SUCOS');
    await ownerPool.query("UPDATE product_category SET name = 'FRUTAS' WHERE id = $1", [subcategory]);
  });

  it('a imagem só sai para terminal da rede e só de produto por peso', async () => {
    const item = await catalogItem();
    const id = await byWeight({ catalogProductId: item.id });
    const image = (terminal, target = item.images[0]) => atTerminal(terminal, 'SELECT * FROM app.pdv_product_image($1)', [target]);
    expect((await image(a.terminal1))[0].content.equals(WEBP)).toBe(true);
    expect(await image(b.terminal1)).toEqual([]);
    expect(await image(a.terminal1, uuidV4())).toEqual([]);
    await asAdmin('SELECT app.update_product($1, $2::jsonb)', [id, JSON.stringify({ displayName: 'Banana', catalogProductId: item.id, soldByWeight: false })]);
    expect(await image(a.terminal1)).toEqual([]);
    await expect(asAdmin('SELECT * FROM app.pdv_product_image($1)', [item.images[0]])).rejects.toThrow();
  });
});

describe('descontos', () => {
  it('"Leve X, pague Y" não aparece nas promoções do produto por peso; o percentual aparece', async () => {
    const id = await byWeight();
    await ownerPool.query(
      `INSERT INTO discount_rule (economic_group_id, name, kind, level, category_id, percent, buy_quantity, pay_quantity, stacking)
       VALUES ($1, 'LEVE 3 PAGUE 2', 'buy_x_pay_y', 'subcategory', $2, NULL, 3, 2, 'cumulative'), ($1, 'FRUTAS 10%', 'product', 'subcategory', $2, 10, NULL, NULL, 'cumulative')`,
      [a.group.id, subcategory],
    );
    const names = async (product) => (await ownerPool.query('SELECT app.product_promotions_at($1, $2, now()) AS r', [product, a.branch1.id])).rows[0].r.map((d) => d.name);
    expect(await names(id)).toEqual(['FRUTAS 10%']);
    expect((await names(await create({ categoryId: subcategory }))).sort()).toEqual(['FRUTAS 10%', 'LEVE 3 PAGUE 2']);
  });
});
