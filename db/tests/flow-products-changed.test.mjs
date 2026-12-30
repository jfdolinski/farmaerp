import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Lista de produtos do Flow com o filtro "alterados desde" (contrato, seção 6): preço, preço "de",
// nome, código de barras ou unidade que mudaram a partir da hora, e os cadastrados depois dela,
// com a hora da alteração (updated_at) e o preço anterior (previous_price).
let a;
const p = {};
let cutoff;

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
const page = (branch, since, after = null, limit = 1001) =>
  asWorker(async (c) => (await c.query('SELECT * FROM app.flow_products($1, $2, $3, $4)', [branch.id, after, limit, since])).rows);
// Hora do banco, com microssegundos, fora de qualquer transação dos passos.
const clock = async () => (await ownerPool.query('SELECT clock_timestamp()::text AS t')).rows[0].t;
const codesOf = (rows) => rows.map((r) => String(r.code));
const byCode = (rows, prod) => rows.find((r) => String(r.code) === prod.code);

async function product({ price = 10, catalogProductId } = {}) {
  const barcode = gtin();
  return asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode, catalogProductId })]);
    if (price !== null) await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, price]);
    const row = (await c.query('SELECT code FROM v_product WHERE id = $1', [rows[0].id])).rows[0];
    return { id: rows[0].id, code: String(row.code), barcode };
  });
}
/** Item do Catálogo com o PMC do Paraná; com a mesma chave, atualiza o item (como a importação). */
const catalogItem = async (sourceKey, pmc) => (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [
  JSON.stringify({ sourceKey, name: `Catálogo ${sourceKey}`, pmc: [{ state: 'PR', value: pmc }] }),
])).rows[0].id;
const setPrice = (prod, branch, price) =>
  asUser(a.admin, (c) => c.query('SELECT app.set_product_price($1, $2, $3, NULL)', [prod.id, branch?.id ?? null, price]));

beforeAll(async () => {
  ({ a } = await createFixtures());
  // A loja referência é outra: as filiais 1 e 2 podem ter preço próprio.
  await ownerPool.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, a.branchFree.id]);
  await asUser(a.admin, (c) => c.query('SELECT app.set_branch_location($1, $2, NULL)', [a.branch1.id, 'PR']));

  // Antes da hora de corte.
  p.untouched = await product();
  p.priceDown = await product({ price: 10 });
  p.samePrice = await product({ price: 10 });
  p.renamed = await product({ price: 10 });
  await setPrice(p.renamed, null, 9);
  p.unit = await product();
  p.barcode = await product();
  p.branchException = await product({ price: 10 });
  p.networkMasked = await product({ price: 10 });
  await setPrice(p.networkMasked, a.branch1, 7);
  p.pmc = await product({ price: 10 });
  // Exceção só da filial 2, antes da hora: não pode contar como preço da filial 1.
  p.otherBranchOld = await product({ price: 10 });
  await setPrice(p.otherBranchOld, a.branch2, 6);
  p.unchangedPmc = await product({ price: 10 });
  await asUser(a.admin, (c) => c.query('SELECT app.add_product_pmc($1, $2, NULL, $3)', [p.unchangedPmc.id, 'PR', 20]));
  p.pages = [];
  for (let i = 0; i < 3; i += 1) p.pages.push(await product({ price: 10 }));
  // PMC que vem do Catálogo, e produto que vai ser ligado a um item do Catálogo depois da hora.
  p.catalogKey = `fpc-${tag()}`;
  p.catalogPmc = await product({ price: 10, catalogProductId: await catalogItem(p.catalogKey, 30) });
  p.linkTarget = await catalogItem(`fpl-${tag()}`, 40);
  p.linked = await product({ price: 10 });
  // PMC do Catálogo que muda porque o fator do código de barras principal mudou.
  p.factor = await product({ price: 10, catalogProductId: await catalogItem(`fpf-${tag()}`, 60) });

  cutoff = await clock();

  // Depois da hora de corte.
  await setPrice(p.priceDown, null, 8);
  await setPrice(p.samePrice, null, 10);
  await setPrice(p.otherBranchOld, null, 10);
  await ownerPool.query("UPDATE product SET display_name = $2 WHERE id = $1", [p.renamed.id, `Renomeado ${tag()}`]);
  await ownerPool.query("UPDATE product SET unit = 'CX' WHERE id = $1", [p.unit.id]);
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    await client.query('UPDATE product_barcode SET is_primary = false WHERE product_id = $1 AND is_primary', [p.barcode.id]);
    p.barcode.newCode = gtin();
    await client.query('INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary) VALUES ($1, $2, $3, true)', [a.group.id, p.barcode.id, p.barcode.newCode]);
    await client.query('COMMIT');
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
  await setPrice(p.branchException, a.branch2, 9.5);
  await setPrice(p.networkMasked, null, 11);
  await asUser(a.admin, (c) => c.query('SELECT app.add_product_pmc($1, $2, NULL, $3)', [p.pmc.id, 'PR', 25]));
  await asUser(a.admin, (c) => c.query('SELECT app.add_product_pmc($1, $2, NULL, $3)', [p.unchangedPmc.id, 'PR', 20]));
  for (const x of p.pages) await setPrice(x, null, 12);
  await catalogItem(p.catalogKey, 35);
  await ownerPool.query('UPDATE product_barcode SET fraction_quantity = 4 WHERE product_id = $1 AND is_primary', [p.factor.id]);
  await ownerPool.query('UPDATE product SET catalog_product_id = $2 WHERE id = $1', [p.linked.id, p.linkTarget]);
  p.created = await product({ price: 4 });
});
afterAll(closePools);

describe('lista de produtos do Flow: alterados desde', () => {
  it('traz só o que mudou de fato a partir da hora, e o cadastrado depois', async () => {
    const rows = await page(a.branch1, cutoff);
    expect(codesOf(rows)).toEqual(
      [p.priceDown, p.renamed, p.unit, p.barcode, p.networkMasked, p.pmc, ...p.pages, p.catalogPmc, p.linked, p.factor, p.created].map((x) => x.code),
    );
    for (const row of rows) expect(row.updated_at.getTime()).toBeGreaterThanOrEqual(new Date(cutoff).getTime() - 1);
  });

  it('preço que caiu: previous_price com o preço de antes', async () => {
    const row = byCode(await page(a.branch1, cutoff), p.priceDown);
    expect(row).toMatchObject({ price: '8.00', previous_price: '10.00' });
  });

  it('nome, unidade e código de barras novos', async () => {
    const rows = await page(a.branch1, cutoff);
    expect(byCode(rows, p.renamed).name).toMatch(/^RENOMEADO /);
    expect(byCode(rows, p.unit).unit).toBe('CX');
    expect(byCode(rows, p.barcode).barcode).toBe(p.barcode.newCode);
  });

  it('com o filtro, previous_price só quando o preço mudou no período', async () => {
    const rows = await page(a.branch1, cutoff);
    // O preço do renomeado mudou antes da hora: sem "de/por".
    expect(byCode(rows, p.renamed)).toMatchObject({ price: '9.00', previous_price: null });
    expect(byCode(rows, p.created)).toMatchObject({ price: '4.00', previous_price: null });
    // Sem o filtro, vai o preço anterior de qualquer época.
    const all = await page(a.branch1, null);
    expect(byCode(all, p.renamed).previous_price).toBe('10.00');
    expect(byCode(all, p.untouched).previous_price).toBeNull();
  });

  it('preço "de" (PMC) que mudou no estado da filial', async () => {
    const row = byCode(await page(a.branch1, cutoff), p.pmc);
    expect(row).toMatchObject({ list_price: '25.00', previous_price: null });
    // Filial 2 sem estado: o PMC não vale para ela.
    expect(codesOf(await page(a.branch2, cutoff))).not.toContain(p.pmc.code);
  });

  it('PMC novo do Catálogo e troca do item do Catálogo', async () => {
    const rows = await page(a.branch1, cutoff);
    expect(byCode(rows, p.catalogPmc)).toMatchObject({ list_price: '35.00', previous_price: null });
    expect(byCode(rows, p.linked)).toMatchObject({ list_price: '40.00', previous_price: null });
    expect(byCode(rows, p.factor)).toMatchObject({ list_price: '15.00', previous_price: null });
    // Na filial 2 (sem estado) o PMC não vale, mas a troca do item conta.
    const two = codesOf(await page(a.branch2, cutoff));
    expect(two).not.toContain(p.catalogPmc.code);
    expect(two).toContain(p.linked.code);
  });

  it('cada filial tem a própria hora: exceção de uma não aparece na outra', async () => {
    const one = codesOf(await page(a.branch1, cutoff));
    const two = await page(a.branch2, cutoff);
    // Preço próprio novo só na filial 2. O preço de todas mudou: vale nas duas (testado também abaixo).
    expect(one).not.toContain(p.branchException.code);
    expect(byCode(two, p.branchException)).toMatchObject({ price: '9.50', previous_price: '10.00' });
    expect(byCode(two, p.networkMasked)).toMatchObject({ price: '11.00', previous_price: '10.00' });
  });

  it('não conta o preço gravado igual nem o PMC repetido', async () => {
    const one = codesOf(await page(a.branch1, cutoff));
    expect(one).not.toContain(p.samePrice.code);
    expect(one).not.toContain(p.unchangedPmc.code);
    expect(one).not.toContain(p.untouched.code);
    // Preço de todas gravado igual: nada muda na filial 1; a 2 perde o preço próprio e muda.
    expect(one).not.toContain(p.otherBranchOld.code);
    expect(byCode(await page(a.branch2, cutoff), p.otherBranchOld)).toMatchObject({ price: '10.00', previous_price: '6.00' });
  });

  it('updated_at sem o filtro: a última alteração de cada produto', async () => {
    const all = await page(a.branch1, null);
    const at = (x) => byCode(all, x).updated_at.getTime();
    expect(at(p.untouched)).toBeLessThan(new Date(cutoff).getTime());
    expect(at(p.samePrice)).toBeLessThan(new Date(cutoff).getTime());
    expect(at(p.priceDown)).toBeGreaterThanOrEqual(new Date(cutoff).getTime() - 1);
    expect(at(p.created)).toBeGreaterThanOrEqual(at(p.priceDown));
  });

  it('pagina pelo código com o filtro, sem repetir nem pular', async () => {
    const all = codesOf(await page(a.branch1, cutoff));
    const seen = [];
    let after = null;
    for (;;) {
      const rows = await page(a.branch1, cutoff, after, 2);
      seen.push(...codesOf(rows));
      if (rows.length < 2) break;
      after = rows[rows.length - 1].code;
    }
    expect(seen).toEqual(all);
  });

  it('hora antes de tudo traz a filial inteira; hora no futuro, nada', async () => {
    const before = await ownerPool.query("SELECT (now() - interval '1 day')::text AS t");
    expect(codesOf(await page(a.branch1, before.rows[0].t))).toEqual(codesOf(await page(a.branch1, null)));
    const future = await ownerPool.query("SELECT (now() + interval '1 day')::text AS t");
    expect(await page(a.branch1, future.rows[0].t)).toEqual([]);
  });

  it('hora sem sentido é recusada', async () => {
    for (const since of ['infinity', '-infinity']) {
      await expect(page(a.branch1, since)).rejects.toSatisfy(hasCode('FA005'));
    }
  });

  it('o registro de nome, unidade e código de barras só grava mudança de fato', async () => {
    const count = async (prod) => Number((await ownerPool.query('SELECT count(*) AS n FROM product_label_event WHERE product_id = $1', [prod.id])).rows[0].n);
    const n = await count(p.untouched);
    await ownerPool.query('UPDATE product SET display_name = display_name, unit = unit WHERE id = $1', [p.untouched.id]);
    await ownerPool.query('UPDATE product_barcode SET is_primary = true WHERE product_id = $1 AND is_primary', [p.untouched.id]);
    expect(await count(p.untouched)).toBe(n);
    const fields = (await ownerPool.query('SELECT field FROM product_label_event WHERE product_id = $1 ORDER BY created_at, id', [p.barcode.id])).rows.map((r) => r.field);
    // Cadastro (principal entrou), principal saiu e o novo entrou.
    expect(fields).toEqual(['barcode', 'barcode', 'barcode']);
  });

  it('o registro é imutável e só aparece para quem vê produtos do grupo', async () => {
    await expect(ownerPool.query("UPDATE product_label_event SET field = 'unit' WHERE product_id = $1", [p.renamed.id])).rejects.toThrow();
    const seen = await asUser(a.admin, async (c) => (await c.query('SELECT field FROM v_product_label_event WHERE product_id = $1', [p.renamed.id])).rows);
    expect(seen.map((r) => r.field)).toContain('name');
  });
});
