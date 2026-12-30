import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, ownerPool, postInvoice, randomRoot } from './helpers.mjs';

// Entrada confiável: a nota em conferência recebe o sinal quando o fornecedor e cada produto dela têm as
// últimas 10 entradas sem alteração. O painel e a nota aberta dão sempre a mesma resposta.

let a;
let b;
let manager;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Gerente só da filial 1.
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Gerente da entrada confiável'])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [manager.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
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
const XML = '<nfeProc>entrada confiável</nfeProc>';
const SHA = createHash('sha256').update(XML).digest('hex');

/** Fornecedor com o mesmo CNPJ e o mesmo código de produto em todas as notas. */
async function supplierWith(client, productCount = 1) {
  const emitter = branchCnpj(randomRoot(), 1);
  const lines = [];
  for (let n = 0; n < productCount; n += 1) {
    const barcode = gtin();
    await client.query('SELECT app.create_product($1::jsonb)', [JSON.stringify({ displayName: `Produto ${barcode}`, barcode })]);
    lines.push({ supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode });
  }
  /** Importa uma nota do fornecedor, com os produtos informados (todos, por padrão). */
  const note = async (itemData = {}, { only = lines, branch = a.branch1 } = {}) => {
    const number = randomInt(1, 999_999_999);
    const total = (21 * only.length).toFixed(2);
    const data = {
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
      purpose: 1, environment: 2, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
      destCnpj: branch.cnpj, emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA CONFIAVEL LTDA', state: 'SP' },
      totals: { products: total, invoice: total },
      items: only.map((line, index) => ({
        number: index + 1, ...line, description: `ITEM ${index + 1}`, ncm: '30049099', cfop: '6102', unit: 'CX',
        quantity: '2.0000', unitPrice: '10.5', productsValue: '21.00', batches: [], ...itemData,
      })),
    };
    const { rows: [{ id }] } = await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify(data), XML, SHA]);
    return id;
  };
  const posted = async (times, itemData = {}, options = {}) => {
    const ids = [];
    for (let n = 0; n < times; n += 1) {
      const id = await note(itemData, options);
      await postInvoice(client, id);
      ids.push(id);
    }
    return ids;
  };
  return { lines, note, posted };
}
const itemsOf = (client, id) =>
  client.query('SELECT * FROM purchase_invoice_item WHERE invoice_id = $1 ORDER BY item_number', [id]).then((r) => r.rows);
const as = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
/** O sinal da nota aberta, conferindo que o painel concorda. */
async function trustOf(client, id) {
  const { rows: [{ t, p }] } = await client.query('SELECT app.purchase_invoice_trust($1) AS t, app.purchase_entry_panel(NULL) AS p', [id]);
  expect(p.rows.find((row) => row.id === id).trusted).toBe(t?.trusted ?? false);
  return t;
}

describe('entrada confiável', () => {
  it('nove entradas não bastam; a décima dá o sinal, e a nota lançada deixa de ter', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client);
      await supplier.posted(9);
      const id = await supplier.note();
      expect(await trustOf(client, id)).toEqual({
        trusted: false, required: 10, blocker: null, supplier: { clean: 9, reason: 'few' }, products: 1, products_ok: 0,
        missing: [{ item_number: 1, name: expect.any(String), clean: 9, reason: 'few' }],
      });
      await supplier.posted(1);
      expect(await trustOf(client, id)).toEqual({
        trusted: true, required: 10, blocker: null, supplier: { clean: 10, reason: null }, products: 1, products_ok: 1, missing: [],
      });
      await postInvoice(client, id);
      expect(await trustOf(client, id)).toBeNull();
    });
  }, 60_000);

  it('produto novo ou sem ligação deixa a nota de fora e diz qual é', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client, 2);
      await supplier.posted(3);
      await supplier.posted(7, {}, { only: [supplier.lines[0]] });
      const id = await supplier.note();
      expect(await trustOf(client, id)).toMatchObject({
        trusted: false, supplier: { clean: 10 }, products: 2, products_ok: 1, missing: [{ item_number: 2, clean: 3, reason: 'few' }],
      });
      // Só o produto conhecido: confiável.
      expect(await trustOf(client, await supplier.note({}, { only: [supplier.lines[0]] }))).toMatchObject({ trusted: true });
      const unlinked = await supplier.note({}, { only: [supplier.lines[0], { supplierCode: 'NOVO-1', barcode: null }] });
      expect(await trustOf(client, unlinked)).toMatchObject({ trusted: false, missing: [{ item_number: 2, name: 'ITEM 2', clean: 0, reason: 'unlinked' }] });
    });
  }, 60_000);

  it('alteração na Manutenção tira o sinal de todas as notas do fornecedor, até completar 10 limpas', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client, 2);
      const ids = await supplier.posted(10);
      const other = await supplier.note({}, { only: [supplier.lines[1]] });
      expect(await trustOf(client, other)).toMatchObject({ trusted: true });
      const [first] = await itemsOf(client, ids.at(-1));
      await client.query('SELECT app.change_purchase_item_fractions($1, $2::jsonb, $3)', [
        ids.at(-1), JSON.stringify([{ itemId: first.id, fraction: 2 }]), 'Caixa com 2 unidades']);
      // O outro produto continua limpo; quem trava é o fornecedor.
      expect(await trustOf(client, other)).toMatchObject({ trusted: false, supplier: { clean: 0, reason: 'changed' }, products_ok: 1, missing: [] });
      const id = await supplier.note();
      expect((await trustOf(client, id)).missing).toEqual([{ item_number: 1, name: expect.any(String), clean: 0, reason: 'changed' }]);
      await supplier.posted(9);
      expect(await trustOf(client, id)).toMatchObject({ trusted: false, supplier: { clean: 9, reason: 'changed' } });
      await supplier.posted(1);
      expect(await trustOf(client, id)).toMatchObject({ trusted: true, products_ok: 2 });
    });
  }, 90_000);

  it('alteração na conferência também conta', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client);
      await supplier.posted(10);
      const changed = await supplier.note();
      const [line] = await itemsOf(client, changed);
      await client.query('SELECT app.set_purchase_item_fraction($1, 3)', [line.id]);
      // A própria nota já não é confiável: o fracionamento de hoje é outro.
      expect(await trustOf(client, changed)).toMatchObject({ trusted: false, supplier: { clean: 10 }, missing: [{ clean: 0, reason: 'fraction' }] });
      await postInvoice(client, changed);
      expect(await trustOf(client, await supplier.note())).toMatchObject({
        trusted: false, supplier: { clean: 0, reason: 'changed' }, missing: [{ clean: 0, reason: 'changed' }],
      });
    });
  }, 60_000);

  it('fracionamento trocado no cadastro e unidade diferente deixam o produto de fora', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client);
      await supplier.posted(10);
      expect(await trustOf(client, await supplier.note({ unit: 'UN' }))).toMatchObject({
        trusted: false, supplier: { clean: 10 }, missing: [{ clean: 0, reason: 'unit' }],
      });
      const id = await supplier.note({ unit: 'cx' });
      expect(await trustOf(client, id)).toMatchObject({ trusted: true });
      const [line] = await itemsOf(client, id);
      await client.query('SELECT app.update_product_supplier($1, 5)', [line.product_supplier_id]);
      expect(await trustOf(client, id)).toMatchObject({ trusted: false, supplier: { clean: 10 }, missing: [{ clean: 0, reason: 'fraction' }] });
    });
  }, 60_000);

  it('entrada com erro quebra a sequência do fornecedor, e a conferência que não bateu tira o sinal da nota', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client);
      await supplier.posted(10);
      const wrong = await supplier.note();
      const [line] = await itemsOf(client, wrong);
      await client.query('SELECT app.submit_purchase_checkin($1, $2::jsonb)', [wrong, JSON.stringify([{ item_id: line.id, stock_quantity: 1 }])]);
      expect(await trustOf(client, wrong)).toMatchObject({ trusted: false, blocker: 'divergence', supplier: { clean: 10 }, missing: [] });
      await client.query('SELECT app.accept_purchase_checkin($1, $2)', [wrong, 'Faltou uma caixa na entrega']);
      await client.query('SELECT app.confirm_purchase_payable($1, NULL)', [wrong]);
      expect(await trustOf(client, await supplier.note())).toMatchObject({
        trusted: false, blocker: null, supplier: { clean: 0, reason: 'divergence' }, missing: [],
      });
    });
  }, 60_000);

  it('nota estornada não conta', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client);
      const ids = await supplier.posted(10);
      const id = await supplier.note();
      expect(await trustOf(client, id)).toMatchObject({ trusted: true });
      await client.query('SELECT app.reverse_purchase_invoice($1, $2)', [ids.at(-1), 'Lançada na data errada']);
      expect(await trustOf(client, id)).toMatchObject({ trusted: false, supplier: { clean: 9, reason: 'few' } });
    });
  }, 60_000);

  it('contam as entradas de outra filial, também para quem só vê a sua; outra rede não vê nada', async () => {
    await asUser(a.admin.id, async (client) => {
      const supplier = await supplierWith(client);
      await supplier.posted(10, {}, { branch: a.branch2 });
      const id = await supplier.note();
      const seen = await trustOf(client, id);
      expect(seen).toMatchObject({ trusted: true });
      const elsewhere = await supplier.note({}, { branch: a.branch2 });
      await as(client, manager);
      expect(await trustOf(client, id)).toEqual(seen);
      const read = (noteId) => client.query('SELECT app.purchase_invoice_trust($1) AS t', [noteId]).then((r) => r.rows[0].t);
      expect(await read(elsewhere)).toBeNull();
      await as(client, b.admin);
      expect(await read(id)).toBeNull();
    });
  }, 60_000);
});
