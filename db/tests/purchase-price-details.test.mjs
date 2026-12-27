import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Telas de preço: o que veio na nota e as promoções na data da entrada (purchase_price_rows) e a
// opção "Respeita PMC" mudada fora do cadastro (set_product_uses_pmc).

let a;
let b;
let viewer;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Só vê compras e produtos: não muda preço nem o cadastro.
  const { rows: [role] } = await ownerPool.query(
    `INSERT INTO role (economic_group_id, name) VALUES ($1, 'Consulta de preços') RETURNING *`, [a.group.id],
  );
  await ownerPool.query(
    `INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('purchases.view', 'products.view')`,
    [role.id],
  );
  viewer = (await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Consulta de preços'],
  )).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [viewer.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [viewer.id, role.id]);
});
afterAll(closePools);

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
const XML = '<nfeProc>conteúdo de teste</nfeProc>';
/** Nota de um item do produto (ligado pelo cEAN), lançada. */
async function enter(client, prod, { value = 20, quantity = 2, description = 'DIPIRONA 500MG CX 10 COMP', supplierCode } = {}) {
  const emitterCnpj = branchCnpj(randomRoot(), 1);
  const number = randomInt(1, 999_999_999);
  const total = value.toFixed(2);
  const data = {
    accessKey: accessKey(emitterCnpj, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
    purpose: 1, environment: 2, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
    destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DE PRECOS LTDA', state: 'SP' },
    totals: { products: total, invoice: total },
    items: [{
      number: 1, supplierCode: supplierCode ?? `C-${randomBytes(3).toString('hex')}`, barcode: prod.code, description, ncm: '30049099',
      cfop: '6102', unit: 'CX', quantity: quantity.toFixed(4), unitPrice: String(value / quantity), productsValue: total, batches: [],
    }],
  };
  const id = (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), XML, createHash('sha256').update(XML).digest('hex'),
  ])).rows[0].id;
  await postInvoice(client, id);
  return id;
}
async function product(client, data = {}) {
  const code = gtin();
  const id = (await client.query('SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: `Produto ${randomBytes(4).toString('hex')}`, barcode: code, ...data }),
  ])).rows[0].id;
  return { id, code };
}
const rule = (client, data) => client.query('SELECT app.create_discount_rule($1::jsonb) AS id', [JSON.stringify({
  name: 'Desconto de teste', kind: 'product', level: 'product', percent: 10, stacking: 'cumulative', ...data,
})]).then((r) => r.rows[0].id);
const screen = (client, id) => client.query('SELECT app.purchase_price_update($1) AS p', [id]).then((r) => r.rows[0].p);
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};

describe('linha da atualização de preços', () => {
  it('traz o nome no XML, o código de barras, o código no fornecedor, o fracionamento e a data da entrada', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client, { fractionQuantity: 10 });
      // A primeira entrada dá o custo de antes; a segunda muda o custo e aparece na tela.
      await enter(client, prod, { value: 20 });
      const id = await enter(client, prod, { value: 30, supplierCode: 'FORN-778', description: 'DIPIRONA SODICA 500MG C/10' });
      const [row] = (await screen(client, id)).items;
      const { rows: [posted] } = await client.query(
        "SELECT max(created_at) AS at FROM purchase_invoice_event WHERE invoice_id = $1 AND kind = 'posted'", [id],
      );
      expect(row).toMatchObject({
        product_id: prod.id, xml_name: 'DIPIRONA SODICA 500MG C/10', barcode: prod.code, supplier_code: 'FORN-778', fraction: 10,
        promotions: [],
      });
      expect(new Date(row.entered_at).getTime()).toBe(posted.at.getTime());
    });
  });

  it('promoção: só as regras que pegam o produto, na filial da nota, válidas na data da entrada', async () => {
    await asUser(a.admin.id, async (client) => {
      const family = (await client.query("SELECT app.create_product_group('price_family', $1) AS id", [`Família ${randomInt(1e9)}`])).rows[0].id;
      const prod = await product(client, { priceFamilyId: family });
      const other = await product(client);
      await client.query('SELECT app.set_product_price($1, NULL, 30, $2)', [prod.id, 'Tabela']);
      await enter(client, prod, { value: 10 });

      const until = '2099-12-31T23:59:59-03:00';
      // Valem: a promoção do produto (rede), a da família na filial da nota e a de quantidade.
      await rule(client, { name: 'Promoção da semana', kind: 'promotion', percent: 15, productLookup: prod.code, validTo: until });
      await rule(client, { name: 'Família na loja 1', level: 'price_family', productGroupId: family, branchId: a.branch1.id, percent: 5 });
      await rule(client, { name: 'Leve 3', kind: 'quantity', minQuantity: 3, percent: 8, productLookup: prod.code });
      // Preço promocional em lote (tela Descontos > Novo desconto por produto).
      const batch = (await client.query('SELECT app.create_product_promotions($1, $2::jsonb) AS r', ['Oferta em lote', JSON.stringify([
        { line: 1, productId: prod.id, promoPrice: 25, stacking: 'exclusive', start: '2026-01-01', end: '2099-12-30' },
      ])])).rows[0].r;
      expect(batch).toMatchObject({ created: 1 });
      // Não valem: outra filial, outro produto, padrão da loja, cupom, começa depois, já acabou.
      await rule(client, { name: 'Só na loja 2', branchId: a.branch2.id, productLookup: prod.code });
      await rule(client, { name: 'Outro produto', productLookup: other.code });
      await rule(client, { name: 'Padrão da loja', level: 'store_default' });
      await rule(client, { name: 'Cupom', kind: 'coupon', coupon: 'PROMO10', productLookup: prod.code });
      await rule(client, { name: 'Natal', productLookup: prod.code, validFrom: '2099-12-01T00:00:00-03:00', validTo: until });
      await rule(client, { name: 'Antiga', productLookup: prod.code, validFrom: '2026-01-01T00:00:00-03:00', validTo: '2026-02-01T00:00:00-03:00' });

      const id = await enter(client, prod, { value: 12 });
      const [row] = (await screen(client, id)).items;
      expect(row.promotions.map((p) => p.name).sort()).toEqual(['FAMÍLIA NA LOJA 1', 'LEVE 3', 'OFERTA EM LOTE', 'PROMOÇÃO DA SEMANA']);
      expect(row.promotions.find((p) => p.name === 'OFERTA EM LOTE')).toMatchObject({ kind: 'promotion', promo_price: 25, percent: null });
      expect(row.promotions.find((p) => p.name === 'PROMOÇÃO DA SEMANA')).toMatchObject({
        kind: 'promotion', percent: 15, branch_only: false,
      });
      expect(new Date(row.promotions.find((p) => p.name === 'PROMOÇÃO DA SEMANA').valid_to).toISOString()).toBe('2100-01-01T02:59:59.000Z');
      expect(row.promotions.find((p) => p.name === 'FAMÍLIA NA LOJA 1')).toMatchObject({ percent: 5, branch_only: true, valid_to: null });
    });
  });

  it('regra encerrada depois da entrada ainda valia na data dela', async () => {
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const prod = await product(client);
      const ruleId = await rule(client, { name: 'Encerrada', productLookup: prod.code, validFrom: '2026-01-01T00:00:00-03:00' });
      await client.query('SELECT app.end_discount_rule($1)', [ruleId]);
      const at = async (when) => (await client.query(
        'SELECT app.product_promotions_at($1, $2, $3) AS p', [prod.id, a.branch1.id, when],
      )).rows[0].p.map((p) => p.name);
      const { rows: [{ now }] } = await client.query('SELECT now()');
      expect(await at(new Date(now.getTime() - 3_600_000))).toEqual(['ENCERRADA']);
      expect((await client.query('SELECT app.product_promotions_at($1, $2, clock_timestamp()) AS p', [prod.id, a.branch1.id])).rows[0].p).toEqual([]);
      // Grupo de outra rede não enxerga a regra pela filial dele.
      expect((await client.query('SELECT app.product_promotions_at($1, $2, now()) AS p', [prod.id, b.branch1.id])).rows[0].p).toEqual([]);
    });
  });

  it('a lista de pendências traz os campos novos', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      await enter(client, prod, { value: 20 });
      await enter(client, prod, { value: 26, supplierCode: 'PEND-1' });
      const { rows: [{ p }] } = await client.query('SELECT app.pending_purchase_prices() AS p');
      expect(p.items.find((item) => item.product_id === prod.id)).toMatchObject({ supplier_code: 'PEND-1', barcode: prod.code, fraction: 1 });
    });
  });
});

describe('Respeita PMC fora do cadastro', () => {
  const setUsesPmc = (client, id, value) =>
    client.query('SELECT app.set_product_uses_pmc($1, $2) AS changed', [id, value]).then((r) => r.rows[0].changed);
  const usesPmc = (client, id) => client.query('SELECT uses_pmc FROM v_product WHERE id = $1', [id]).then((r) => r.rows[0].uses_pmc);

  it('liga e desliga; ligado, o preço acima do PMC é recusado', async () => {
    await asUser(a.admin.id, async (client) => {
      await client.query('SELECT app.set_branch_location($1, $2, $3)', [a.branch1.id, 'SP', null]);
      const prod = await product(client);
      await client.query('SELECT app.add_product_pmc($1, $2, NULL, 50)', [prod.id, 'SP']);
      expect(await usesPmc(client, prod.id)).toBe(false);
      expect(await setUsesPmc(client, prod.id, true)).toBe(true);
      expect(await setUsesPmc(client, prod.id, true)).toBe(false);
      expect(await usesPmc(client, prod.id)).toBe(true);
      const { rows: [row] } = await client.query('SELECT updated_by FROM product WHERE id = $1', [prod.id]);
      expect(row.updated_by).toBe(a.admin.id);
      await expectCode(client, () => client.query('SELECT app.set_product_price($1, $2, 60, $3)', [prod.id, a.branch1.id, 'Acima']), 'FA610');
      expect(await setUsesPmc(client, prod.id, false)).toBe(true);
      await client.query('SELECT app.set_product_price($1, $2, 60, $3)', [prod.id, a.branch1.id, 'Acima']);
      await expectCode(client, () => setUsesPmc(client, prod.id, null), 'FA005');
    });
  });

  it('sem permissão de preço nem de cadastro, recusa; produto de outra rede não é encontrado', async () => {
    // Produto gravado de verdade: as outras sessões precisam enxergar.
    const client = await ownerPool.connect();
    let id;
    try {
      await client.query('BEGIN');
      await setUser(client, a.admin.id);
      ({ id } = await product(client));
      await client.query('COMMIT');
    } finally {
      client.release();
    }
    await asUser(viewer.id, async (client) => {
      await expectCode(client, () => setUsesPmc(client, id, true), 'FA002');
    });
    await asUser(b.admin.id, async (client) => {
      await expectCode(client, () => setUsesPmc(client, id, true), 'FA006');
    });
  });
});

describe('intervalo de alteração de preço', () => {
  it('sem margem para sugerir, não há diferença: sai da lista, a menos que o preço não passe do custo', async () => {
    await asUser(a.admin.id, async (client) => {
      const prod = await product(client);
      const setPrice = (price) => client.query('SELECT app.set_product_price($1, NULL, $2, $3)', [prod.id, price, 'Tabela']);
      // Primeira entrada e sem margem no cadastro: não há de onde sugerir. O custo unitário é 10.
      const invoice = await enter(client, prod, { value: 20 });
      const row = async () => (await screen(client, invoice)).items[0];
      expect(await row()).toMatchObject({ network_price: null, suggested_price: null, in_range: false });
      await setPrice(15);
      expect(await row()).toMatchObject({ network_price: 15, suggested_price: null, price_range: null, in_range: true });
      await setPrice(9);
      expect(await row()).toMatchObject({ network_price: 9, suggested_price: null, in_range: false });
    });
  });

  it('vale o nível mais específico, com os limites incluídos; decidido sai do intervalo; vazio não descarta', async () => {
    await asUser(a.admin.id, async (client) => {
      const category = async (parent, name) =>
        (await client.query('SELECT app.create_product_category($1, $2) AS id', [parent, `${name} ${randomInt(1e9)}`])).rows[0].id;
      const range = (id, min, max) => client.query('SELECT app.set_category_price_range($1, $2, $3)', [id, min, max]);
      const department = await category(null, 'Departamento');
      const middle = await category(department, 'Categoria');
      const sub = await category(middle, 'Subcategoria');
      const prod = await product(client, { categoryId: sub });
      await enter(client, prod, { value: 20 });
      await client.query('SELECT app.set_product_price($1, NULL, 20, $2)', [prod.id, 'Tabela']);
      const invoice = await enter(client, prod, { value: 22 });
      const row = async () => (await screen(client, invoice)).items[0];
      const first = await row();
      expect(first).toMatchObject({ in_range: false, price_range: null });
      const difference = Math.round((first.suggested_price - first.network_price) * 100) / 100;
      expect(difference).not.toBe(0);

      // O do departamento vale para o produto; o limite conta.
      await range(department, difference, difference);
      expect(await row()).toMatchObject({ in_range: true, price_range: { min: difference, max: difference } });
      // O da categoria vence o do departamento, e o da subcategoria vence os dois.
      await range(middle, difference + 0.01, difference + 5);
      expect((await row()).in_range).toBe(false);
      await range(sub, difference - 1, difference + 1);
      expect((await row()).in_range).toBe(true);
      // Vazio volta a usar o do nível de cima.
      await range(sub, null, null);
      expect(await row()).toMatchObject({ in_range: false, price_range: { min: Math.round((difference + 0.01) * 100) / 100 } });
      // O preço da rede não mudou e o produto ainda pode ser aplicado; decidido, sai da lista.
      expect((await row()).network_price).toBe(first.network_price);
      await client.query('SELECT app.apply_purchase_prices($1, $2::jsonb)', [invoice, JSON.stringify([{ product_id: prod.id, price: 21 }])]);
      expect(await screen(client, invoice)).toMatchObject({ applied: 1, items: [] });
      await expectCode(client, () => range(sub, 1, null), 'FA414');
      await expectCode(client, () => range(sub, 2, 1), 'FA414');
    });
    const other = await asUser(b.admin.id, async (client) =>
      (await client.query('SELECT app.create_product_category(NULL, $1) AS id', [`Outro ${randomInt(1e9)}`])).rows[0].id);
    await asUser(a.admin.id, (client) => expectCode(client, () => client.query('SELECT app.set_category_price_range($1, 0, 1)', [other]), 'FA006'));
    await asUser(viewer.id, (client) => expectCode(client, () => client.query('SELECT app.set_category_price_range($1, 0, 1)', [other]), 'FA002'));
  });
});
