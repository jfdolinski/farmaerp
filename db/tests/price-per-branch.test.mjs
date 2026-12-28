import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, postInvoice, randomRoot } from './helpers.mjs';

// Preço só por filial, com loja referência (0359): mudar nela, na entrada ou na importação muda todas;
// mudar em outra filial, só nela. Custo de referência vazio vem da última entrada.
let a;
let b;
beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
async function newProduct(client) {
  const barcode = gtin();
  const { rows } = await client.query('SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: `Preço ${randomBytes(4).toString('hex')}`, barcode }),
  ]);
  return { id: rows[0].id, barcode };
}
const setPrice = (client, id, branch, price, reason = null) =>
  client.query('SELECT app.set_product_price($1, $2, $3, $4)', [id, branch?.id ?? null, price, reason]);
const setPricing = (client, id, branch, margin, cost) =>
  client.query('SELECT app.set_product_pricing($1, $2, $3, $4, NULL)', [id, branch?.id ?? null, margin, cost]);
const saveRow = (client, id, branch, data) =>
  client.query('SELECT app.save_product_price_row($1, $2, $3::jsonb, NULL)', [id, branch.id, JSON.stringify(data)]);
/** [preço, margem, custo] da filial. */
const at = async (client, id, branch) => {
  const { rows: [r] } = await client.query(
    'SELECT app.effective_price($1, $2)::float AS p, e.margin_percent::float AS m, e.reference_cost::float AS c FROM app.effective_pricing($1, $2) e',
    [id, branch.id],
  );
  return [r.p, r.m, r.c];
};
const all = async (client, id) => [await at(client, id, a.branch1), await at(client, id, a.branch2), await at(client, id, a.branchFree)];
const reference = async (client, group = a.group) =>
  (await client.query('SELECT app.price_reference_branch($1) AS id', [group.id])).rows[0].id;

/** Transação do dono do banco, com o usuário marcado, sempre desfeita. */
async function inOwner(user, fn) {
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    await client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
    return await fn(client);
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}

describe('loja referência', () => {
  it('é a primeira filial da rede, uma por grupo', async () => {
    expect(await reference(ownerPool)).toBe(a.branch1.id);
    expect(await reference(ownerPool, b.group)).toBe(b.branch1.id);
    const { rows } = await ownerPool.query(
      'SELECT count(*)::int AS n FROM v_branch v JOIN company c ON c.id = v.company_id WHERE c.economic_group_id = $1 AND v.price_reference', [a.group.id],
    );
    expect(rows[0].n).toBe(1);
  });

  it('trocar não muda o que cada filial pratica; depois, mudar na nova muda todas', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await newProduct(client);
      const plain = await newProduct(client);
      await setPrice(client, plain.id, null, 5);
      await saveRow(client, id, a.branch1, { price: 20, cost: 10 });
      await saveRow(client, id, a.branch2, { price: 25, cost: 11 });
      const before = await all(client, id);
      expect(before).toEqual([[20, 50, 10], [25, 56, 11], [20, 50, 10]]);

      await client.query('SELECT app.set_price_reference($1)', [a.branch2.id]);
      expect(await reference(client)).toBe(a.branch2.id);
      expect(await all(client, id)).toEqual(before);
      expect(await all(client, plain.id)).toEqual([[5, null, null], [5, null, null], [5, null, null]]);

      await saveRow(client, id, a.branch2, { price: 30 });
      expect((await all(client, id)).map((x) => x[0])).toEqual([30, 30, 30]);
      // Agora a filial 1 é uma filial comum: a mudança nela fica só nela.
      await saveRow(client, id, a.branch1, { price: 28 });
      expect((await all(client, id)).map((x) => x[0])).toEqual([28, 30, 30]);
    });
  });

  it('só troca quem administra a estrutura, e só para filial da rede', async () => {
    await asUser(a.admin.id, async (client) => {
      await expect(client.query('SELECT app.set_price_reference($1)', [b.branch1.id])).rejects.toSatisfy(hasCode('FA006'));
    });
    const { rows: [user] } = await ownerPool.query(
      'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Sem estrutura'],
    );
    await asUser(user.id, async (client) => {
      await expect(client.query('SELECT app.set_price_reference($1)', [a.branch2.id])).rejects.toSatisfy(hasCode('FA002'));
    });
  });

  it('excluída a referência, a filial mais antiga assume sem mudar os preços', async () => {
    await inOwner(a.admin, async (client) => {
      const { id } = await newProduct(client);
      const { rows: [extra] } = await client.query(
        "INSERT INTO branch (company_id, region_id, name, cnpj, created_at) SELECT company_id, region_id, 'Referência de passagem', $2, now() + interval '1 hour' FROM branch WHERE id = $1 RETURNING *",
        [a.branch1.id, branchCnpj(a.branch1.cnpj.slice(0, 8), 9000)],
      );
      expect(extra.price_reference).toBe(false);
      await setPrice(client, id, null, 10);
      // Filial nova nasce com o preço de todas.
      expect((await at(client, id, extra))[0]).toBe(10);
      await setPrice(client, id, extra, 12);
      await client.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, extra.id]);
      await client.query('UPDATE branch SET deleted_at = now() WHERE id = $1', [extra.id]);
      expect(await reference(client)).toBe(a.branch1.id);
      expect((await all(client, id)).map((x) => x[0])).toEqual([10, 10, 10]);
      await saveRow(client, id, a.branch1, { price: 11 });
      expect((await all(client, id)).map((x) => x[0])).toEqual([11, 11, 11]);
    });
  });
});

describe('mudar o preço', () => {
  it('na loja referência muda todas, com preço, margem e custo próprios encerrados', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await newProduct(client);
      await saveRow(client, id, a.branch1, { price: 20, cost: 10, margin: 50 });
      await saveRow(client, id, a.branch2, { price: 16, cost: 12 });
      expect(await all(client, id)).toEqual([[20, 50, 10], [16, 25, 12], [20, 50, 10]]);
      const { rows } = await client.query('SELECT app.price_exceptions($1) AS e', [id]);
      expect(rows[0].e).toEqual([{ branch_id: a.branch2.id, branch_name: a.branch2.name, price: 16 }]);

      await saveRow(client, id, a.branch1, { cost: 12, price: 24 });
      expect(await all(client, id)).toEqual([[24, 50, 12], [24, 50, 12], [24, 50, 12]]);
      expect((await client.query('SELECT app.price_exceptions($1) AS e', [id])).rows[0].e).toEqual([]);
    });
  });

  it('só o preço na referência: a filial fica com o custo dela, e a margem acompanha', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await newProduct(client);
      await saveRow(client, id, a.branch1, { price: 20, cost: 10 });
      await saveRow(client, id, a.branch2, { cost: 15 });
      await saveRow(client, id, a.branch1, { price: 30 });
      expect(await all(client, id)).toEqual([[30, 66.67, 10], [30, 50, 15], [30, 66.67, 10]]);
    });
  });

  it('a margem digitada fica quando dá o preço; preço abaixo do custo fica com margem zero', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await newProduct(client);
      // 0,07 com 33% dá 0,10; de volta, o preço daria 30%.
      await saveRow(client, id, a.branch1, { price: 0.1, cost: 0.07, margin: 33 });
      expect(await at(client, id, a.branch1)).toEqual([0.1, 33, 0.07]);
      await saveRow(client, id, a.branch1, { price: 5, cost: 10, margin: -100 });
      expect(await at(client, id, a.branch1)).toEqual([5, 0, 10]);
    });
  });

  it('erro no meio não grava nada; preço vazio é recusado', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id } = await newProduct(client);
      await saveRow(client, id, a.branch1, { price: 20, cost: 10 });
      for (const data of [{ price: null }, { price: 0, cost: 5 }]) {
        await client.query('SAVEPOINT s');
        await expect(saveRow(client, id, a.branch1, data)).rejects.toSatisfy(hasCode('FA613'));
        await client.query('ROLLBACK TO s');
      }
      expect(await at(client, id, a.branch1)).toEqual([20, 50, 10]);
    });
  });

  it('na referência precisa da permissão em todas; em outra filial, só nela', async () => {
    await inOwner(a.admin, async (client) => {
      const { id } = await newProduct(client);
      await setPrice(client, id, null, 10);
      const { rows: [user] } = await client.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Preço local']);
      const { rows: [role] } = await client.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Preço ${randomBytes(3).toString('hex')}`]);
      await client.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code IN ('products.price', 'products.view')", [role.id]);
      for (const branch of [a.branch1, a.branch2]) {
        await client.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
        await client.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch.id]);
      }
      await client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
      await saveRow(client, id, a.branch2, { price: 9 });
      expect(await all(client, id)).toEqual([[10, null, null], [9, null, null], [10, null, null]]);
      const { rows: [{ p }] } = await client.query('SELECT app.product_pricing($1) AS p', [id]);
      expect(p.reference_branch_id).toBe(a.branch1.id);
      expect(p.branches.map((x) => [x.branch_id, x.can_edit])).toEqual(expect.arrayContaining([[a.branch1.id, false], [a.branch2.id, true]]));
      await expect(saveRow(client, id, a.branch1, { price: 9 })).rejects.toSatisfy(hasCode('FA002'));
    });
  });
});

describe('custo da última entrada', () => {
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
  async function enter(client, barcode, value) {
    const emitter = branchCnpj(randomRoot(), 1);
    const number = randomInt(1, 999_999_999);
    const xml = `<nfeProc>${number}</nfeProc>`;
    const { rows } = await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [JSON.stringify({
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1, purpose: 1, environment: 2,
      protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00', destCnpj: a.branch2.cnpj,
      emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DO CUSTO LTDA', state: 'SP' }, totals: { products: value, invoice: value },
      items: [{ number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode, description: 'ITEM', ncm: '30049099', cfop: '6102',
        unit: 'CX', quantity: '1', unitPrice: value, productsValue: value, batches: [] }],
    }), xml, createHash('sha256').update(xml).digest('hex')]);
    await postInvoice(client, rows[0].id);
  }

  it('sem custo, a entrada preenche em todas; com custo, ela não mexe; o preço não muda', async () => {
    await asUser(a.admin.id, async (client) => {
      const { id, barcode } = await newProduct(client);
      await setPrice(client, id, null, 20);
      await enter(client, barcode, '8.00');
      expect(await all(client, id)).toEqual([[20, null, 8], [20, null, 8], [20, null, 8]]);
      await enter(client, barcode, '9.00');
      expect((await all(client, id)).map((x) => x[2])).toEqual([8, 8, 8]);

      const other = await newProduct(client);
      await setPricing(client, other.id, null, 30, null);
      await enter(client, other.barcode, '7.00');
      expect((await at(client, other.id, a.branch1)).slice(1)).toEqual([30, 7]);
    });
  });
});
