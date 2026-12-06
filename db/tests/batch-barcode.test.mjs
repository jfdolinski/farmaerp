import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, closePools, createFixtures } from './helpers.mjs';

// Código de barras do lote: EAN-13 do sistema com "29", único, imutável; aparece no estoque da
// retaguarda e desce para o caixa.

let a;

beforeAll(async () => {
  a = (await createFixtures()).a;
});

afterAll(closePools);

/** Dígito verificador do EAN-13 calculado aqui, sem o banco. */
const eanDigit = (body) => {
  const total = [...body].reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 1 : 3), 0);
  return String((10 - (total % 10)) % 10);
};

async function productWithBatch(client, number = 'L1') {
  const product = (await client.query(
    'INSERT INTO product (economic_group_id, display_name) VALUES ($1, $2) RETURNING id', [a.group.id, `Lote ${number}`],
  )).rows[0].id;
  await client.query('UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2', [product, a.branch1.id]);
  const batch = (await client.query(
    'SELECT app.batch_for_entry($1, $2, $3, $4, $5, NULL) AS id', [a.group.id, a.branch1.id, product, number, '2030-06-30'],
  )).rows[0].id;
  const { rows: [row] } = await client.query('SELECT barcode FROM product_batch WHERE id = $1', [batch]);
  return { product, batch, barcode: row.barcode };
}

describe('código de barras do lote', () => {
  it('EAN-13 com o dígito verificador certo', async () => {
    await asOwner(async (client) => {
      const { rows: [row] } = await client.query("SELECT app.ean13('400638133393') AS code");
      expect(row.code).toBe('4006381333931');
    });
  });

  it('lote novo nasce com o código do sistema, diferente para cada lote', async () => {
    await asOwner(async (client) => {
      const first = await productWithBatch(client, 'L1');
      const second = await productWithBatch(client, 'L2');
      for (const { barcode } of [first, second]) {
        expect(barcode).toMatch(/^29\d{11}$/);
        expect(barcode.slice(12)).toBe(eanDigit(barcode.slice(0, 12)));
      }
      expect(first.barcode).not.toBe(second.barcode);
    });
  });

  it('o código informado na criação é trocado pelo do sistema', async () => {
    await asOwner(async (client) => {
      const { product } = await productWithBatch(client);
      const { rows: [row] } = await client.query(
        `INSERT INTO product_batch (economic_group_id, branch_id, product_id, batch_number, expires_on, barcode)
         VALUES ($1, $2, $3, 'OUTRO', '2030-01-01', '2900000000001') RETURNING barcode`,
        [a.group.id, a.branch1.id, product],
      );
      expect(row.barcode).not.toBe('2900000000001');
      expect(row.barcode).toMatch(/^29\d{11}$/);
    });
  });

  it('o código não muda depois de criado', async () => {
    await asOwner(async (client) => {
      const { batch } = await productWithBatch(client);
      await expect(client.query("UPDATE product_batch SET barcode = '2999999999994' WHERE id = $1", [batch]))
        .rejects.toThrow('não pode ser alterado');
    });
  });

  it('a pesquisa de estoque acha pelo código e mostra o código do lote', async () => {
    await asOwner(async (client) => {
      const { product, batch, barcode } = await productWithBatch(client);
      await client.query(
        `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason)
         VALUES ($1, $2, $3, $4, 'adjustment', 3, 'teste')`, [a.group.id, a.branch1.id, product, batch],
      );
      const { rows } = await client.query('SELECT product_id, batch_barcode FROM app.stock_overview($1)', [barcode]);
      expect(rows).toEqual([{ product_id: product, batch_barcode: barcode }]);

      const { rows: [pdv] } = await client.query('SELECT data FROM app.pdv_stock_data($1, ARRAY[$2]::uuid[])', [a.branch1.id, product]);
      expect(pdv.data.batches).toEqual([expect.objectContaining({ id: batch, number: 'L1', barcode })]);
    });
  });
});
