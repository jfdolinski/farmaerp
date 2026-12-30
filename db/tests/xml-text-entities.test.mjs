import { readFileSync } from 'node:fs';
import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, expect, it } from 'vitest';
import { asOwner, branchCnpj, closePools, createFixtures, randomRoot, setUser } from './helpers.mjs';

// A correção do texto gravado com as entidades do XML ("F&amp;F"): roda a própria migration sobre uma nota
// importada como a leitura antiga fazia, e desfaz tudo.
let a;
beforeAll(async () => {
  ({ a } = await createFixtures());
});
afterAll(closePools);

const MIGRATION = readFileSync(new URL('../migrations/0369_xml_text_entities.sql', import.meta.url), 'utf8');

function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  return `${base}${total % 11 < 2 ? 0 : 11 - (total % 11)}`;
}

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

it('acerta fornecedor, nota, item, código do fornecedor, conteúdo e nome do produto', async () => {
  await asOwner(async (client) => {
    await setUser(client, a.admin.id);
    const emitter = branchCnpj(randomRoot(), 1);
    const number = randomInt(1, 999_999_999);
    const code = `A&amp;${randomBytes(3).toString('hex')}`;
    const xml = '<nfeProc>F&amp;F</nfeProc>';
    const data = {
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
      purpose: 1, environment: 2, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
      destCnpj: a.branch1.cnpj, emitter: { cnpj: emitter, legalName: 'F&amp;F Distribuidora Ltda', state: 'SP' },
      totals: { products: '21.00', invoice: '21.00' },
      items: [{
        number: 1, supplierCode: code, barcode: null, description: 'SABONETE J&amp;J &quot;90G&quot;', cfop: '6102', unit: 'CX',
        quantity: '2.0000', unitPrice: '10.5', productsValue: '21.00', batches: [],
      }],
    };
    const { rows: [{ id }] } = await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
      JSON.stringify(data), xml, createHash('sha256').update(xml).digest('hex')]);
    const { rows: [{ product }] } = await client.query('SELECT app.create_product($1::jsonb) AS product', [
      JSON.stringify({ displayName: `Sabonete J&amp;J ${number}`, barcode: gtin() })]);
    const { rows: [item] } = await client.query('SELECT id FROM purchase_invoice_item WHERE invoice_id = $1', [id]);
    await client.query('SELECT app.link_purchase_item($1, $2)', [item.id, product]);
    await client.query('ALTER TABLE purchase_invoice DISABLE TRIGGER USER');
    await client.query('UPDATE purchase_invoice SET content = $2::jsonb, content_read_at = now() WHERE id = $1', [
      id, JSON.stringify({ emit: { xNome: 'F&amp;F "Distribuidora"' }, obs: 'MEDIDA &quot;G&quot;' })]);
    await client.query('ALTER TABLE purchase_invoice ENABLE TRIGGER USER');

    await client.query(MIGRATION);

    const { rows: [fixed] } = await client.query(
      `SELECT i.emitter_name, i.content, s.legal_name, it.description, it.supplier_code, ps.supplier_code AS link_code,
              ps.supplier_description, p.display_name, d.xml
         FROM purchase_invoice i JOIN supplier s ON s.id = i.supplier_id
         JOIN purchase_invoice_item it ON it.invoice_id = i.id
         JOIN product_supplier ps ON ps.id = it.product_supplier_id
         JOIN product p ON p.id = it.product_id
         JOIN purchase_invoice_document d ON d.invoice_id = i.id
        WHERE i.id = $1`, [id]);
    const right = code.replace('&amp;', '&');
    expect(fixed).toEqual({
      emitter_name: 'F&F Distribuidora Ltda', legal_name: 'F&F DISTRIBUIDORA LTDA',
      content: { emit: { xNome: 'F&F "Distribuidora"' }, obs: 'MEDIDA "G"' },
      description: 'SABONETE J&J "90G"', supplier_code: right, link_code: right, supplier_description: 'SABONETE J&J "90G"',
      display_name: `SABONETE J&J ${number}`, xml,
    });
    // Os gatilhos voltaram: o que veio do XML continua sem poder mudar.
    await client.query('SAVEPOINT s');
    await expect(client.query("UPDATE purchase_invoice SET emitter_name = 'Outro' WHERE id = $1", [id])).rejects.toMatchObject({ code: 'FA104' });
    await client.query('ROLLBACK TO s');
  });
}, 60_000);
