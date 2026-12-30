import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Emissão de etiquetas: produtos por filtro com os valores dos campos na filial, melhor desconto,
// registro da emissão, permissões e isolamento entre grupos.

let a;
let b;
let stranger;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const product = async (client, name, price) => {
  const barcode = gtin();
  const id = (await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: name, barcode })])).rows[0].id;
  if (price != null) await client.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [id, price]);
  const code = (await client.query('SELECT code FROM product WHERE id = $1', [id])).rows[0].code;
  return { id, barcode, name, code: String(code) };
};
const rule = (client, data) =>
  client.query('SELECT app.create_discount_rule($1::jsonb) AS id', [JSON.stringify({
    name: 'Desconto de teste', kind: 'product', level: 'product', percent: 10, stacking: 'cumulative', ...data,
  })]).then((r) => r.rows[0].id);
const pull = (client, branchId, filter) =>
  client.query('SELECT app.label_products($1, $2::jsonb) AS x', [branchId, JSON.stringify(filter)]).then((r) => r.rows[0].x);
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
/** Nota de entrada de ontem com um item do produto (ligado pelo cEAN), lançada na filial 1. */
async function enter(client, prod, quantity) {
  const emitterCnpj = branchCnpj(randomRoot(), 1);
  const number = randomInt(1, 999_999_999);
  const issuedAt = new Date(Date.now() - 86400_000).toISOString();
  const data = {
    accessKey: accessKey(emitterCnpj, number), series: 1, number, issuedAt, operationType: 1,
    purpose: 1, environment: 2, protocolNumber: '135260000000001', authorizedAt: issuedAt,
    destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DE ETIQUETAS LTDA', state: 'SP' },
    totals: { products: '20.00', invoice: '20.00' },
    items: [{
      number: 1, supplierCode: `C-${tag()}`, barcode: prod.barcode, description: 'DIPIRONA 500MG CX 10 COMP', ncm: '30049099',
      cfop: '6102', unit: 'CX', quantity: quantity.toFixed(4), unitPrice: String(20 / quantity), productsValue: '20.00', batches: [],
    }],
  };
  const id = (await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), XML, createHash('sha256').update(XML).digest('hex'),
  ])).rows[0].id;
  await postInvoice(client, id);
  return { id, number };
}
const template = (client) =>
  client.query('SELECT app.save_label_template(NULL, $1::jsonb) AS id', [JSON.stringify({
    name: `Emissão ${tag()}`, pageWidth: 210, pageHeight: 297, marginTop: 8.8, marginLeft: 7.2, columns: 3, rows: 11,
    labelWidth: 63.5, labelHeight: 25.4, gapX: 2.5, gapY: 0, elements: [],
  })]).then((r) => r.rows[0].id);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Pessoa do grupo sem nenhuma permissão de produto.
  stranger = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Sem acesso ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [stranger.id, a.branch1.id]);
});
afterAll(closePools);

describe('produtos para a etiqueta', () => {
  it('busca avulsa devolve os campos da etiqueta com o preço da filial', async () => {
    await asUser(a.admin.id, async (client) => {
      const name = `Dipirona etiqueta ${tag()}`.toUpperCase();
      const p = await product(client, name, 10);
      await client.query('SELECT app.set_product_price($1, $2, 12.5, NULL)', [p.id, a.branch2.id]);
      const byName = await pull(client, a.branch1.id, { source: 'search', query: name });
      expect(byName.truncated).toBe(false);
      expect(byName.items).toHaveLength(1);
      expect(byName.items[0]).toMatchObject({ product_id: p.id, name, barcode: p.barcode, discount_name: null });
      expect(byName.items[0].data).toMatchObject({
        'product.name': name, 'product.barcode': p.barcode, 'product.unit': 'UN', 'product.price': 10,
        'discount.price': null, 'discount.percent': null, 'discount.min_quantity': null, 'discount.valid_until': null,
        'discount.savings': null, 'discount.total': null, 'discount.pay_quantity': null,
        'product.active_ingredient': null, 'product.previous_price': null, 'branch.name': a.branch1.name, 'branch.whatsapp': null,
      });
      expect(byName.items[0].data['print.date']).toBe(new Date(Date.now() - 3 * 3600_000).toISOString().slice(0, 10));
      expect(byName.items[0].data['product.code']).toBe(String(byName.items[0].code));
      // Pelo código de barras e pelo código interno; na outra filial sai o preço dela.
      const byBarcode = await pull(client, a.branch2.id, { source: 'search', query: p.barcode });
      expect(byBarcode.items.map((i) => i.product_id)).toEqual([p.id]);
      expect(byBarcode.items[0].data['product.price']).toBe(12.5);
      const byCode = await pull(client, a.branch1.id, { source: 'search', query: String(byName.items[0].code) });
      expect(byCode.items.map((i) => i.product_id)).toContain(p.id);
      // Lista de produtos, na ordem pedida; produto desconhecido some.
      const other = await product(client, `Outro ${tag()}`, 3);
      const byIds = await pull(client, a.branch1.id, { source: 'ids', ids: [other.id, '01900000-0000-7000-8000-000000000000', p.id] });
      expect(byIds.items.map((i) => i.product_id)).toEqual([other.id, p.id]);
    });
  });

  it('escolhe o desconto de menor preço final e informa quantidade mínima e validade', async () => {
    await asUser(a.admin.id, async (client) => {
      const p = await product(client, `Desconto etiqueta ${tag()}`, 20);
      await rule(client, { name: 'DEZ POR CENTO', productLookup: p.code, percent: 10 });
      let item = (await pull(client, a.branch1.id, { source: 'ids', ids: [p.id] })).items[0];
      expect(item.discount_name).toBe('DEZ POR CENTO');
      expect(item.data).toMatchObject({ 'product.price': 20, 'discount.price': 18, 'discount.percent': 10, 'discount.min_quantity': 1, 'discount.valid_until': null });
      // Leve 3 pague 2 dá 13,33 por unidade: ganha dos 10%.
      await rule(client, { name: 'LEVE 3 PAGUE 2', kind: 'buy_x_pay_y', productLookup: p.code, percent: undefined, buyQuantity: 3, payQuantity: 2 });
      item = (await pull(client, a.branch1.id, { source: 'ids', ids: [p.id] })).items[0];
      expect(item.discount_name).toBe('LEVE 3 PAGUE 2');
      expect(item.data).toMatchObject({ 'discount.price': 13.33, 'discount.percent': 33.35, 'discount.min_quantity': 3 });
      // Levando 3, paga 2 cheios: o total não herda o arredondamento por unidade.
      expect(item.data).toMatchObject({ 'discount.total': 40, 'discount.pay_quantity': 2, 'discount.savings': 6.67 });
      // Promoção com preço fixo menor ainda, com validade: a etiqueta mostra o último dia.
      const today = new Date(Date.now() - 3 * 3600_000).toISOString().slice(0, 10);
      const created = (await client.query('SELECT app.create_discount_rules($1, $2::jsonb) AS r', ['Oferta da semana', JSON.stringify([
        { line: 1, targetId: p.id, promoPrice: 9.9, stacking: 'cumulative', branchId: null, start: today, end: '2099-03-10', reason: '' },
      ])])).rows[0].r;
      expect(created).toEqual({ created: 1, errors: [] });
      item = (await pull(client, a.branch1.id, { source: 'ids', ids: [p.id] })).items[0];
      expect(item.discount_name).toBe('OFERTA DA SEMANA');
      expect(item.data).toMatchObject({ 'discount.price': 9.9, 'discount.percent': 50.5, 'discount.min_quantity': 1, 'discount.valid_until': '2099-03-10' });
      // Desconto só de outra filial não entra.
      const q = await product(client, `Só filial ${tag()}`, 10);
      await rule(client, { name: 'Da filial 2', productLookup: q.code, percent: 50, branchId: a.branch2.id });
      expect((await pull(client, a.branch1.id, { source: 'ids', ids: [q.id] })).items[0].data['discount.price']).toBeNull();
      expect((await pull(client, a.branch2.id, { source: 'ids', ids: [q.id] })).items[0].data['discount.price']).toBe(5);
    });
  });

  it('preço anterior só quando baixou nos últimos 30 dias', async () => {
    // Gravados de verdade: a data do preço antigo só dá para pôr como dono da tabela.
    const client = await appPool.connect();
    let old;
    let recent;
    try {
      await client.query('BEGIN');
      await setUser(client, a.admin.id);
      old = await product(client, `Baixou há 31 dias ${tag()}`);
      recent = await product(client, `Baixou há 29 dias ${tag()}`);
      await client.query('COMMIT');
    } finally {
      client.release();
    }
    for (const [p, days] of [[old, 31], [recent, 29]]) {
      await ownerPool.query(
        `INSERT INTO product_price (economic_group_id, product_id, price, created_at)
         VALUES ($1, $2, 14, now() - interval '60 days'), ($1, $2, 12, now() - make_interval(days => $3::int))`, [a.group.id, p.id, days]);
    }
    await asUser(a.admin.id, async (c) => {
      const { items } = await pull(c, a.branch1.id, { source: 'ids', ids: [old.id, recent.id] });
      expect(items.map((i) => [i.data['product.price'], i.data['product.previous_price']])).toEqual([[12, null], [12, 14]]);
    });
  });

  it('preço anterior, desconto por quantidade e o WhatsApp da filial', async () => {
    await asUser(a.admin.id, async (client) => {
      const p = await product(client, `Remarcado ${tag()}`, 10);
      const data = async (branch = a.branch1) => (await pull(client, branch.id, { source: 'ids', ids: [p.id] })).items[0].data;
      expect((await data())['product.previous_price']).toBeNull();
      await client.query('SELECT app.set_product_price($1, NULL, 14, NULL)', [p.id]);
      expect(await data()).toMatchObject({ 'product.price': 14, 'product.previous_price': null });
      await client.query('SELECT app.set_product_price($1, NULL, 12, NULL)', [p.id]);
      expect(await data()).toMatchObject({ 'product.price': 12, 'product.previous_price': 14 });
      await rule(client, { name: 'A PARTIR DE 4', kind: 'quantity', productLookup: p.code, percent: 50, minQuantity: 4 });
      expect(await data()).toMatchObject({ 'discount.price': 6, 'discount.min_quantity': 4, 'discount.total': 24, 'discount.pay_quantity': null, 'discount.savings': 6 });
    });
    // A filial 1 tem número próprio e a 2 usa o dela.
    const instance = () => `suri-${randomBytes(16).toString('hex')}`;
    const { rows } = await ownerPool.query(
      `INSERT INTO branch_whatsapp (economic_group_id, branch_id, instance_name, uses_branch_id, status, phone)
       VALUES ($1, $2, $4, NULL, 'connected', '5541999990000'), ($1, $3, $5, $2, 'disconnected', NULL) RETURNING id`,
      [a.group.id, a.branch1.id, a.branch2.id, instance(), instance()]);
    try {
      await asUser(a.admin.id, async (client) => {
        const p = await product(client, `Com WhatsApp ${tag()}`, 10);
        for (const branch of [a.branch1, a.branch2]) {
          const { items } = await pull(client, branch.id, { source: 'ids', ids: [p.id] });
          expect(items[0].data).toMatchObject({ 'branch.name': branch.name, 'branch.whatsapp': '5541999990000' });
        }
      });
    } finally {
      await ownerPool.query('UPDATE branch_whatsapp SET deleted_at = now() WHERE id = ANY ($1)', [rows.map((row) => row.id)]);
    }
  });

  it('filtro de descontos: vigentes e os que começam no período', async () => {
    await asUser(a.admin.id, async (client) => {
      const now = await product(client, `Vigente ${tag()}`, 10);
      const later = await product(client, `Futuro ${tag()}`, 10);
      const plain = await product(client, `Sem desconto ${tag()}`, 10);
      await rule(client, { productLookup: now.code, percent: 20 });
      await rule(client, { productLookup: later.code, percent: 30, validFrom: '2098-01-10T12:00:00Z' });
      const current = (await pull(client, a.branch1.id, { source: 'discount' })).items;
      const ids = current.map((i) => i.product_id);
      expect(ids).toContain(now.id);
      expect(ids).not.toContain(later.id);
      expect(ids).not.toContain(plain.id);
      expect(current.find((i) => i.product_id === now.id).data['discount.price']).toBe(8);
      // O que começa no período sai com os valores do dia em que começa.
      const starting = (await pull(client, a.branch1.id, { source: 'discount', mode: 'starting', from: '2098-01-01T00:00:00Z', to: '2098-01-31T00:00:00Z' })).items;
      expect(starting.map((i) => i.product_id)).toEqual([later.id]);
      expect(starting[0].data['discount.price']).toBe(7);
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'discount', mode: 'starting' }), 'FA356');
    });
  });

  it('filtro de preços alterados respeita a data e a filial', async () => {
    await asUser(a.admin.id, async (client) => {
      const p = await product(client, `Preço novo ${tag()}`, 10);
      const onlyOther = await product(client, `Preço da outra ${tag()}`, null);
      await client.query('SELECT app.set_product_price($1, $2, 7, NULL)', [onlyOther.id, a.branch2.id]);
      const recent = (await pull(client, a.branch1.id, { source: 'price_changed' })).items;
      const found = recent.find((i) => i.product_id === p.id);
      expect(found.changed_at).not.toBeNull();
      expect(recent.map((i) => i.product_id)).not.toContain(onlyOther.id);
      expect((await pull(client, a.branch2.id, { source: 'price_changed' })).items.map((i) => i.product_id)).toContain(onlyOther.id);
      const future = await pull(client, a.branch1.id, { source: 'price_changed', since: '2099-01-01T00:00:00Z' });
      expect(future.items).toEqual([]);
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'price_changed', since: 'ontem' }), 'FA356');
    });
  });

  it('produtos de uma nota de entrada e preços agendados saem com a quantidade e o preço novo', async () => {
    await asUser(a.admin.id, async (client) => {
      const p = await product(client, `Da nota ${tag()}`, 10);
      const invoice = await enter(client, p, 4);
      const invoices = (await client.query('SELECT app.label_invoices($1) AS x', [a.branch1.id])).rows[0].x;
      expect(invoices.find((i) => i.id === invoice.id)).toMatchObject({ number: invoice.number, emitter_name: 'DISTRIBUIDORA DE ETIQUETAS LTDA' });
      const fromInvoice = (await pull(client, a.branch1.id, { source: 'invoice', invoiceId: invoice.id })).items;
      expect(fromInvoice).toHaveLength(1);
      expect(fromInvoice[0]).toMatchObject({ product_id: p.id, invoice_quantity: 4 });
      // A nota é da filial 1: pela filial 2 não sai nada.
      expect((await pull(client, a.branch2.id, { source: 'invoice', invoiceId: invoice.id })).items).toEqual([]);
      // Preço agendado para amanhã: a etiqueta já sai com ele; o vigente vem ao lado.
      const tomorrow = new Date(Date.now() - 3 * 3600_000 + 86400_000).toISOString().slice(0, 10);
      await client.query('SELECT app.apply_purchase_prices($1, $2::jsonb, $3::date)', [invoice.id, JSON.stringify([{ product_id: p.id, price: 22, margin: 54.55 }]), tomorrow]);
      const scheduled = (await pull(client, a.branch1.id, { source: 'scheduled' })).items;
      const found = scheduled.find((i) => i.product_id === p.id);
      expect(found).toMatchObject({ scheduled_for: tomorrow, current_price: 10 });
      // O preço vai subir: não há "de/por".
      expect(found.data).toMatchObject({ 'product.price': 22, 'product.previous_price': null });
      expect((await pull(client, a.branch2.id, { source: 'scheduled' })).items.map((i) => i.product_id)).not.toContain(p.id);
    });
  });

  it('recusa filtro desconhecido, quem não vê produtos e a filial de outro grupo', async () => {
    await asUser(a.admin.id, async (client) => {
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'tudo' }), 'FA356');
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'search', query: '-' }), 'FA356');
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'ids', ids: ['x'] }), 'FA356');
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'invoice', invoiceId: 'x' }), 'FA356');
      await expectCode(client, () => pull(client, b.branch1.id, { source: 'discount' }), 'FA002');
    });
    await asUser(stranger.id, async (client) => {
      await expectCode(client, () => pull(client, a.branch1.id, { source: 'discount' }), 'FA002');
      await expectCode(client, () => client.query('SELECT app.label_invoices($1)', [a.branch1.id]), 'FA002');
      await expectCode(client, () => client.query('SELECT app.label_prints()'), 'FA002');
    });
    // Produto de outro grupo não aparece nem pela lista de ids.
    const foreign = await asUser(b.admin.id, (client) => product(client, `Do grupo B ${tag()}`, 5));
    await asUser(a.admin.id, async (client) => {
      expect((await pull(client, a.branch1.id, { source: 'ids', ids: [foreign.id] })).items).toEqual([]);
    });
  });
});

describe('registro da emissão', () => {
  it('guarda quem emitiu, o modelo, os produtos e o preço que saiu; a linha não muda depois', async () => {
    await asUser(a.admin.id, async (client) => {
      const p = await product(client, `Emitido ${tag()}`, 10);
      const q = await product(client, `Emitido ${tag()}`, 4);
      await rule(client, { productLookup: p.code, percent: 25 });
      const templateId = await template(client);
      const id = (await client.query('SELECT app.record_label_print($1, $2, $3::jsonb) AS id', [
        a.branch1.id, templateId, JSON.stringify([{ productId: p.id, quantity: 3 }, { productId: q.id, quantity: 1 }]),
      ])).rows[0].id;
      const { rows: [row] } = await client.query('SELECT * FROM v_label_print WHERE id = $1', [id]);
      expect(row).toMatchObject({ branch_id: a.branch1.id, template_id: templateId, user_id: a.admin.id, label_count: 4 });
      expect(row.items).toEqual([
        { product_id: p.id, quantity: 3, price: 10, discount_price: 7.5 },
        { product_id: q.id, quantity: 1, price: 4, discount_price: null },
      ]);
      const history = (await client.query('SELECT app.label_prints($1) AS x', [a.branch1.id])).rows[0].x;
      expect(history[0]).toMatchObject({ id, label_count: 4, product_count: 2, user_name: a.admin.name });
      expect((await client.query('SELECT app.label_prints($1) AS x', [a.branch2.id])).rows[0].x.map((h) => h.id)).not.toContain(id);
      // Entradas inválidas.
      const record = (branch, tpl, items) => client.query('SELECT app.record_label_print($1, $2, $3::jsonb)', [branch, tpl, JSON.stringify(items)]);
      await expectCode(client, () => record(a.branch1.id, templateId, []), 'FA357');
      await expectCode(client, () => record(a.branch1.id, templateId, [{ productId: p.id, quantity: 0 }]), 'FA357');
      await expectCode(client, () => record(a.branch1.id, templateId, [{ productId: p.id, quantity: 1.5 }]), 'FA357');
      await expectCode(client, () => record(a.branch1.id, templateId, [{ productId: '01900000-0000-7000-8000-000000000000', quantity: 1 }]), 'FA357');
      await expectCode(client, () => record(a.branch1.id, '01900000-0000-7000-8000-000000000000', [{ productId: p.id, quantity: 1 }]), 'FA006');
      await expectCode(client, () => record(b.branch1.id, templateId, [{ productId: p.id, quantity: 1 }]), 'FA002');
      // A aplicação não grava nem altera direto na tabela.
      await client.query('SAVEPOINT s');
      await expect(client.query('UPDATE label_print SET label_count = 9 WHERE id = $1', [id])).rejects.toThrow();
      await client.query('ROLLBACK TO s');
    });
    await asUser(b.admin.id, async (client) => {
      expect((await client.query('SELECT count(*)::int AS n FROM v_label_print')).rows[0].n).toBe(0);
    });
    await asUser(stranger.id, async (client) => {
      expect((await client.query('SELECT count(*)::int AS n FROM v_label_print')).rows[0].n).toBe(0);
    });
  });
});
