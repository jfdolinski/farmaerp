import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Importação do cadastro de produtos por planilha: a chave é o código anterior; cria ou atualiza,
// linha a linha, e a conferência não grava nada.

let a;
let b;
const tag = () => randomBytes(4).toString('hex');
function barcode() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const check = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (check % 10)) % 10}`;
}
async function run(user, rows, apply = true) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
    const { rows: result } = await client.query('SELECT app.import_products($1::jsonb, $2) AS r', [
      JSON.stringify(rows.map((row, index) => ({ line: index + 2, ...row }))), apply,
    ]);
    await client.query('COMMIT');
    return result[0].r;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const productOf = async (legacy, group = a.group.id) => (await ownerPool.query(
  `SELECT p.id, p.code, p.display_name, p.own_manufacturer, p.legacy_code,
          (SELECT dep.name FROM product_category sub JOIN product_category cat ON cat.id = sub.parent_id
             JOIN product_category dep ON dep.id = cat.parent_id WHERE sub.id = p.category_id) AS department,
          (SELECT array_agg(b.code ORDER BY b.is_primary DESC, b.code) FROM product_barcode b WHERE b.product_id = p.id AND b.deleted_at IS NULL) AS barcodes,
          (SELECT b.is_internal FROM product_barcode b WHERE b.product_id = p.id AND b.is_primary AND b.deleted_at IS NULL) AS internal,
          (SELECT pp.price::float FROM product_price pp WHERE pp.product_id = p.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
            ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) AS price,
          (SELECT jsonb_build_object('margin', pr.margin_percent::float, 'cost', pr.reference_cost::float) FROM product_pricing pr
            WHERE pr.product_id = p.id AND pr.branch_id IS NULL AND pr.deleted_at IS NULL ORDER BY pr.created_at DESC, pr.id DESC LIMIT 1) AS pricing
     FROM product p WHERE p.economic_group_id = $1 AND p.legacy_code = $2 AND p.deleted_at IS NULL`, [group, legacy],
)).rows[0];
const count = async (table, where = 'true') =>
  (await ownerPool.query(`SELECT count(*)::int AS n FROM ${table} WHERE economic_group_id = $1 AND ${where}`, [a.group.id])).rows[0].n;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('importação de produtos por planilha', () => {
  it('cria pelo código anterior, com departamento, fabricante, custo, margem e preço', async () => {
    const legacy = `A${tag()}`;
    const code = barcode();
    const department = `Perfumaria ${tag()}`;
    const result = await run(a.admin, [{
      legacy_code: legacy, barcode: code, name: 'Sabonete Teste 90 g', department, manufacturer: 'Fábrica Fictícia',
      cost: '2.5', markup: '100', price: '5.00',
    }]);
    expect(result).toEqual({ applied: true, total: 1, created: 1, updated: 0, unchanged: 0, failed: 0, errors: [] });
    const product = await productOf(legacy);
    expect(product).toMatchObject({
      display_name: 'SABONETE TESTE 90 G', own_manufacturer: 'FÁBRICA FICTÍCIA', department: department.toUpperCase(), barcodes: [code], internal: false,
      price: 5, pricing: { margin: 50, cost: 2.5 },
    });
    // O código do Suri é o da sequência, não o da planilha.
    expect(String(product.code)).not.toBe(legacy);
    // O departamento novo vem com a categoria e a subcategoria "Geral".
    expect(await count('product_category', `name = 'GERAL'`)).toBe(2);
  });

  it('a mesma planilha de novo não muda nada; a corrigida atualiza só o que veio preenchido', async () => {
    const legacy = `B${tag()}`;
    const code = barcode();
    const row = { legacy_code: legacy, barcode: code, name: 'Xampu Teste', department: 'Higiene', manufacturer: 'Marca Um', cost: '10', markup: '50', price: '15' };
    await run(a.admin, [row]);
    const before = await productOf(legacy);
    expect(before.pricing).toEqual({ margin: 33.33, cost: 10 });
    const prices = await count('product_price');
    expect(await run(a.admin, [row])).toMatchObject({ created: 0, updated: 0, unchanged: 1, failed: 0 });
    expect(await count('product_price')).toBe(prices);

    // Só o preço e um código de barras a mais; descrição, fabricante e departamento em branco ficam.
    const second = barcode();
    expect(await run(a.admin, [{ legacy_code: legacy, barcode: second, name: '', department: '', manufacturer: '', cost: '', markup: '', price: '18.9' }]))
      .toMatchObject({ created: 0, updated: 1, unchanged: 0 });
    const after = await productOf(legacy);
    expect(after).toMatchObject({
      id: before.id, code: before.code, display_name: 'XAMPU TESTE', own_manufacturer: 'MARCA UM', department: 'HIGIENE',
      price: 18.9, pricing: { margin: 33.33, cost: 10 },
    });
    expect([...after.barcodes].sort()).toEqual([code, second].sort());
    // Muda a descrição e o departamento; no mesmo departamento a subcategoria não muda.
    await run(a.admin, [{ legacy_code: legacy, name: 'Xampu Teste 200 ml', department: 'Perfumes finos' }]);
    expect(await productOf(legacy)).toMatchObject({ display_name: 'XAMPU TESTE 200 ML', department: 'PERFUMES FINOS' });
    expect(await run(a.admin, [{ legacy_code: legacy, department: 'PERFUMES FINOS' }])).toMatchObject({ unchanged: 1 });
  });

  it('sem código de barras entra com o código do produto como código interno; preço sai do custo e do markup', async () => {
    const legacy = `C${tag()}`;
    await run(a.admin, [{ legacy_code: legacy, name: 'Serviço de aplicação', cost: '8', markup: '25' }]);
    const created = await productOf(legacy);
    expect(created).toMatchObject({ barcodes: [String(created.code).padStart(13, '0')], internal: true, price: 10, pricing: { margin: 20, cost: 8 }, department: null });
    // Sem markup, a margem sai do custo e do preço.
    const other = `C${tag()}`;
    await run(a.admin, [{ legacy_code: other, name: 'Outro serviço', cost: '6', price: '8' }]);
    expect((await productOf(other)).pricing).toEqual({ margin: 25, cost: 6 });
    // Markup que não bate com o preço: vale o preço (custo 10, preço 20 dá 50%, e não os 30% do markup).
    const mismatch = `C${tag()}`;
    await run(a.admin, [{ legacy_code: mismatch, name: 'Markup diferente', cost: '10', markup: '42.86', price: '20' }]);
    expect((await productOf(mismatch)).pricing).toEqual({ margin: 50, cost: 10 });
    // Venda abaixo do custo: margem zero.
    const below = `C${tag()}`;
    await run(a.admin, [{ legacy_code: below, name: 'Abaixo do custo', cost: '10', markup: '-20', price: '8' }]);
    expect((await productOf(below)).pricing).toEqual({ margin: 0, cost: 10 });
  });

  it('linha com erro fica de fora com o motivo, e as outras entram', async () => {
    const good = `D${tag()}`;
    const taken = barcode();
    await run(a.admin, [{ legacy_code: `D${tag()}`, barcode: taken, name: 'Dono do código de barras' }]);
    const result = await run(a.admin, [
      { legacy_code: '', name: 'Sem código anterior' },
      { legacy_code: `D${tag()}`, name: '' },
      { legacy_code: `D${tag()}`, name: 'Preço com letra', price: 'doze' },
      { legacy_code: `D${tag()}`, name: 'Preço negativo', price: '-1' },
      { legacy_code: `D${tag()}`, name: 'Código de barras de outro', barcode: taken },
      { legacy_code: good, name: 'Linha boa', price: '3.5' },
    ]);
    expect(result).toMatchObject({ total: 6, created: 1, failed: 5 });
    expect(result.errors.map((e) => [e.line, e.sqlstate, e.constraint, e.detail])).toEqual([
      [2, 'FA530', null, null], [3, 'FA531', null, null], [4, 'FA532', null, 'Preço de venda'], [5, 'FA532', null, 'Preço de venda'],
      [6, '23505', 'product_barcode_code_active_key', null],
    ]);
    expect((await productOf(good)).price).toBe(3.5);
    // A linha recusada não deixa nada pela metade.
    expect(await count('product', `display_name = 'Código de barras de outro'`)).toBe(0);
  });

  it('conferir mostra o que aconteceria e não grava nada', async () => {
    const legacy = `E${tag()}`;
    const products = await count('product');
    const categories = await count('product_category');
    const preview = await run(a.admin, [
      { legacy_code: legacy, name: 'Só conferência', department: `Depto ${tag()}`, price: '9.9' },
      { legacy_code: legacy, name: 'Só conferência, corrigido' },
      { legacy_code: `E${tag()}`, name: '' },
    ], false);
    // A segunda linha do mesmo código já conta como atualização.
    expect(preview).toMatchObject({ applied: false, total: 3, created: 1, updated: 1, failed: 1 });
    expect(await productOf(legacy)).toBeUndefined();
    expect(await count('product')).toBe(products);
    expect(await count('product_category')).toBe(categories);
  });

  it('só com a permissão; cada grupo tem os seus códigos; planilha vazia é recusada', async () => {
    const legacy = `F${tag()}`;
    await expect(run(a.viewer, [{ legacy_code: legacy, name: 'Sem permissão' }])).rejects.toSatisfy(hasCode('FA002'));
    await expect(run(a.admin, [])).rejects.toSatisfy(hasCode('FA005'));
    await run(a.admin, [{ legacy_code: legacy, name: 'DO GRUPO A' }]);
    expect(await run(b.admin, [{ legacy_code: legacy, name: 'DO GRUPO B' }])).toMatchObject({ created: 1 });
    expect((await productOf(legacy)).display_name).toBe('DO GRUPO A');
    expect((await productOf(legacy, b.group.id)).display_name).toBe('DO GRUPO B');
  });

  it('planilha de outro sistema: código de barras próprio vira código interno e markup negativo é aceito', async () => {
    const t = tag();
    const own = String(randomInt(100000, 999999));
    const second = barcode();
    const result = await run(a.admin, [
      { legacy_code: `N${t}1`, barcode: own, name: `Produto código próprio ${t}`, cost: '10.65', markup: '-24.98', price: '7.99' },
      // O mesmo código anterior de novo, com outro código de barras: é o mesmo produto.
      { legacy_code: `N${t}1`, barcode: second, name: `Produto código próprio ${t}`, cost: '10.65', markup: '-24.98', price: '7.99' },
      { legacy_code: `N${t}2`, name: `Custo negativo ${t}`, cost: '-1', price: '2' },
      { legacy_code: `N${t}3`, name: `Preço negativo ${t}`, price: '-2' },
      { legacy_code: `N${t}4`, name: `Markup impossível ${t}`, cost: '5', markup: '-100' },
      { legacy_code: `N${t}5`, name: `Sem preço ${t}`, cost: '0', markup: '0', price: '0' },
      { legacy_code: `N${t}6`, name: `Markup menos cem com preço ${t}`, cost: '69.04', markup: '-100', price: '92.74' },
    ]);
    expect(result).toMatchObject({ created: 3, updated: 1, failed: 3 });
    expect(await productOf(`N${t}5`)).toMatchObject({ price: null });
    expect(await productOf(`N${t}6`)).toMatchObject({ price: 92.74, pricing: { margin: 25.56, cost: 69.04 } });
    expect(result.errors.map((e) => [e.line, e.sqlstate, e.detail])).toEqual([
      [4, 'FA532', 'Preço de custo'], [5, 'FA532', 'Preço de venda'], [6, 'FA532', 'Margem de lucro (markup)'],
    ]);
    const product = await productOf(`N${t}1`);
    expect(product).toMatchObject({ internal: true, price: 7.99, pricing: { margin: 0, cost: 10.65 } });
    expect([...product.barcodes].sort()).toEqual([own.padStart(13, '0'), second].sort());
    // De novo: nada muda.
    expect(await run(a.admin, [
      { legacy_code: `N${t}1`, barcode: own, name: `Produto código próprio ${t}`, cost: '10.65', markup: '-24.98', price: '7.99' },
    ])).toMatchObject({ created: 0, updated: 0, unchanged: 1, failed: 0 });
  });
});
