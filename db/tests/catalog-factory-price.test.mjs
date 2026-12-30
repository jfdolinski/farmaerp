import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setUser } from './helpers.mjs';

// PMC e preço fábrica do Catálogo por estado: a sincronização grava uma linha por estado só quando
// o valor muda, e a grade do cadastro mostra os da UF de cada filial.
let a;

async function run(setup, text, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const { rows } = await client.query(text, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asWorker = (text, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'catalog', true)"), text, params);
const asUser = (user, text, params) => run((c) => setUser(c, user.id), text, params);
const sql = (text, params) => ownerPool.query(text, params).then((r) => r.rows);
const digits = (n) => Array.from({ length: n }, () => randomInt(10)).join('');
function gtin() {
  const base = `789${digits(9)}`;
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const apply = (sourceKey, pmc) =>
  asWorker('SELECT app.catalog_sync_apply($1::jsonb) AS r', [
    JSON.stringify([{ sourceKey, name: `Item ${sourceKey}`, barcodes: [], hash: randomBytes(32).toString('hex'), pmc }]),
  ]).then((rows) => rows[0].r);
const rows = (itemId) =>
  sql('SELECT state, value::float AS value, factory_price::float AS factory FROM catalog_product_pmc WHERE catalog_product_id = $1 ORDER BY state, created_at, id', [itemId]);

beforeAll(async () => {
  ({ a } = await createFixtures());
  await sql("UPDATE branch SET state = 'PR', pmc_region = NULL WHERE id = $1", [a.branch1.id]);
  await sql("UPDATE branch SET state = 'SP', pmc_region = NULL WHERE id = $1", [a.branch2.id]);
  // O preço gravado na loja referência vale para todas as filiais: todas precisam de estado.
  await sql(
    "UPDATE branch SET state = 'SP' WHERE state IS NULL AND company_id IN (SELECT id FROM company WHERE economic_group_id = $1)",
    [a.group.id],
  );
});
afterAll(closePools);

describe('preço fábrica do Catálogo', () => {
  it('grava por estado só o que mudou; estado inválido e PMC vazio ficam de fora', async () => {
    const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
    const first = await apply(sourceKey, [
      { state: 'PR', value: 16.1, factoryPrice: 10.5 },
      { state: 'SP', value: 15, factoryPrice: null },
      { state: 'XX', value: 9, factoryPrice: 1 },
      { state: 'RJ', value: null, factoryPrice: 2 },
      { state: 'MG', value: 12, factoryPrice: -1 },
    ]);
    expect(first.failures).toEqual([]);
    const [{ id: itemId }] = await sql('SELECT id FROM catalog_product WHERE source_key = $1', [sourceKey]);
    expect(await rows(itemId)).toEqual([
      { state: 'MG', value: 12, factory: null },
      { state: 'PR', value: 16.1, factory: 10.5 },
      { state: 'SP', value: 15, factory: null },
    ]);
    // Igual: nada novo. Só o preço fábrica do PR mudou: uma linha nova, a antiga fica no histórico.
    await apply(sourceKey, [{ state: 'PR', value: 16.1, factoryPrice: 10.5 }, { state: 'SP', value: 15, factoryPrice: null }]);
    expect(await rows(itemId)).toHaveLength(3);
    await apply(sourceKey, [{ state: 'PR', value: 16.1, factoryPrice: 11 }, { state: 'SP', value: 15, factoryPrice: null }]);
    expect((await rows(itemId)).filter((r) => r.state === 'PR')).toEqual([
      { state: 'PR', value: 16.1, factory: 10.5 },
      { state: 'PR', value: 16.1, factory: 11 },
    ]);
    // O registro é imutável.
    await expect(sql('UPDATE catalog_product_pmc SET factory_price = 1 WHERE catalog_product_id = $1', [itemId])).rejects.toThrow();
  });

  it('a grade do cadastro mostra o PMC e o preço fábrica da UF de cada filial', async () => {
    const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
    await apply(sourceKey, [{ state: 'PR', value: 20, factoryPrice: 14.25 }, { state: 'SP', value: 19, factoryPrice: null }]);
    const [{ id: itemId }] = await sql('SELECT id FROM catalog_product WHERE source_key = $1', [sourceKey]);
    const [{ id: productId }] = await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: `Produto ${sourceKey}`, barcode: gtin(), catalogProductId: itemId }),
    ]);
    const grid = await asUser(a.admin, 'SELECT branch_id, pmc::float AS pmc, factory_price::float AS factory FROM app.product_branch_grid($1)', [productId]);
    expect(grid.find((r) => r.branch_id === a.branch1.id)).toMatchObject({ pmc: 20, factory: 14.25 });
    expect(grid.find((r) => r.branch_id === a.branch2.id)).toMatchObject({ pmc: 19, factory: null });
    // Cópia própria do item (bloquear a atualização) leva o preço fábrica junto.
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [productId]);
    const [{ copy }] = await sql('SELECT catalog_product_id <> $2 AS copy FROM product WHERE id = $1', [productId, itemId]);
    expect(copy).toBe(true);
    const [{ factory }] = await asUser(a.admin, 'SELECT app.effective_factory_price($1, $2, NULL)::float AS factory', [productId, 'PR']);
    expect(factory).toBe(14.25);
  });

  it('PMC e preço fábrica divididos pelo fator do código de barras principal', async () => {
    const sourceKey = `catalogo:${randomInt(1, 999_999_999)}`;
    await apply(sourceKey, [{ state: 'PR', value: 20, factoryPrice: 14.25 }]);
    const [{ id: itemId }] = await sql('SELECT id FROM catalog_product WHERE source_key = $1', [sourceKey]);
    const [{ id: productId }] = await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: `Fator ${sourceKey}`, barcode: gtin(), catalogProductId: itemId, usesPmc: true }),
    ]);
    const now = async () => (await asUser(a.admin, 'SELECT pmc::float AS pmc, factory_price::float AS factory FROM app.product_branch_grid($1) WHERE branch_id = $2', [productId, a.branch1.id]))[0];
    expect(await now()).toEqual({ pmc: 20, factory: 14.25 });
    // O fracionamento do produto vale para o código que não tem um próprio; o do código passa na frente.
    await sql('UPDATE product SET fraction_quantity = 4 WHERE id = $1', [productId]);
    expect(await now()).toEqual({ pmc: 5, factory: 3.56 });
    await sql('UPDATE product_barcode SET fraction_quantity = 10 WHERE product_id = $1', [productId]);
    expect(await now()).toEqual({ pmc: 2, factory: 1.43 });
    // O fator de outro código de barras não conta.
    await sql('INSERT INTO product_barcode (economic_group_id, product_id, code, fraction_quantity) VALUES ($1, $2, $3, 2)', [a.group.id, productId, gtin()]);
    expect(await now()).toEqual({ pmc: 2, factory: 1.43 });
    // O valor baixado continua inteiro, o histórico mostra o dividido e a mudança do fator vai para o Flow.
    expect(await rows(itemId)).toEqual([{ state: 'PR', value: 20, factory: 14.25 }]);
    const history = await asUser(a.admin, "SELECT after_value::float AS value FROM app.product_price_history($1, NULL) WHERE kind = 'pmc'", [productId]);
    expect(history).toEqual([{ value: 2 }]);
    expect(await sql("SELECT count(*)::int AS n FROM product_label_event WHERE product_id = $1 AND field = 'fraction'", [productId])).toEqual([{ n: 2 }]);
    // Com "Respeita PMC", o limite é o dividido.
    await expect(asUser(a.admin, 'SELECT app.set_product_price($1, $2, 2.01, NULL)', [productId, a.branch1.id])).rejects.toMatchObject({ code: 'FA610' });
    await asUser(a.admin, 'SELECT app.set_product_price($1, $2, 2, NULL)', [productId, a.branch1.id]);
    // O PMC de uma nota não passa por cima do Catálogo; o digitado passa, e vale como foi digitado.
    await sql("INSERT INTO product_pmc (economic_group_id, product_id, state, value, source) VALUES ($1, $2, 'PR', 25, 'invoice')", [a.group.id, productId]);
    expect((await now()).pmc).toBe(2);
    await asUser(a.admin, 'SELECT app.add_product_pmc($1, $2, NULL, 3)', [productId, 'PR']);
    expect((await now()).pmc).toBe(3);
  });
});
