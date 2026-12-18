import { randomBytes, randomInt } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Pedido de 17/12: código de barras do produto sempre com 13 dígitos (zeros à esquerda se faltar,
// corte à esquerda se sobrar) e texto digitado em cadastros e lançamentos gravado em maiúscula.

let a;

async function asUser(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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

/** Código com dígito verificador válido, no tamanho pedido (8, 13 ou 14). */
function gtin(length = 13, prefix = '789') {
  let base = prefix;
  while (base.length < length - 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const newProduct = async (barcode, extra = {}) =>
  (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({
    displayName: `Produto ${randomBytes(4).toString('hex')}`, barcode, unit: 'UN', ...extra,
  })]))[0].id;
const barcodes = async (productId) =>
  (await ownerPool.query(
    'SELECT code, is_internal, is_primary FROM product_barcode WHERE product_id = $1 AND deleted_at IS NULL ORDER BY created_at, id',
    [productId],
  )).rows;
const find = async (lookup) => (await asUser(a.admin, 'SELECT app.find_product_id($1) AS id', [lookup]))[0].id;

beforeAll(async () => {
  ({ a } = await createFixtures());
});
afterAll(closePools);

describe('código de barras com 13 dígitos', () => {
  it('normaliza: completa com zeros, corta à esquerda e não mexe no que não é número', async () => {
    const { rows: [row] } = await ownerPool.query(
      `SELECT app.normalize_barcode('78912345') AS short, app.normalize_barcode(' 7891234567895 ') AS exact,
              app.normalize_barcode('17891234567892') AS long, app.normalize_barcode('AB12') AS text,
              app.normalize_barcode(NULL) AS missing`);
    expect(row).toEqual({ short: '0000078912345', exact: '7891234567895', long: '7891234567892', text: 'AB12', missing: null });
  });

  it('código de 8 dígitos é gravado com zeros à esquerda e continua valendo como GTIN', async () => {
    const short = gtin(8);
    const productId = await newProduct(short);
    expect(await barcodes(productId)).toEqual([{ code: short.padStart(13, '0'), is_internal: false, is_primary: true }]);
    // A busca acha pelo que foi lido, com ou sem os zeros.
    expect(await find(short)).toBe(productId);
    expect(await find(short.padStart(13, '0'))).toBe(productId);
  });

  it('código de 13 dígitos fica como está', async () => {
    const code = gtin();
    const productId = await newProduct(code);
    expect(await barcodes(productId)).toEqual([{ code, is_internal: false, is_primary: true }]);
  });

  it('código de 14 dígitos perde o da esquerda; se deixa de ser GTIN válido, vira interno', async () => {
    // Zero na frente de um código de 13 válido: o corte devolve o próprio código, ainda válido.
    const unit = gtin();
    const first = await newProduct(`0${unit}`);
    expect(await barcodes(first)).toEqual([{ code: unit, is_internal: false, is_primary: true }]);

    // Caixa (DUN-14): os 13 da direita não fecham o dígito verificador.
    let box = gtin(14, '1789');
    while ((await ownerPool.query('SELECT app.is_valid_gtin($1) AS ok', [box.slice(1)])).rows[0].ok) box = gtin(14, '1789');
    const second = await newProduct(box);
    expect(await barcodes(second)).toEqual([{ code: box.slice(1), is_internal: true, is_primary: true }]);
    // O leitor lê os 14 dígitos da caixa e acha o produto.
    expect(await find(box)).toBe(second);
  });

  it('código adicional segue a mesma regra e o repetido depois de normalizar é recusado', async () => {
    const productId = await newProduct(gtin());
    const short = gtin(8);
    await asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [productId, JSON.stringify({ code: short })]);
    expect((await barcodes(productId)).map((b) => b.code)).toContain(short.padStart(13, '0'));
    await expect(asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [productId, JSON.stringify({ code: short.padStart(13, '0') })]))
      .rejects.toMatchObject({ code: '23505' });
  });

  it('letras e código vazio são recusados (FA358), também no código interno', async () => {
    const productId = await newProduct(gtin());
    for (const code of ['ABC123', '789-123', ' ']) {
      await expect(asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [productId, JSON.stringify({ code, isInternal: true })]))
        .rejects.toSatisfy(hasCode('FA358'));
    }
  });

  it('código interno curto é completado com zeros', async () => {
    const internal = String(randomInt(100_000, 999_999));
    const productId = await newProduct(internal, { barcodeIsInternal: true });
    expect(await barcodes(productId)).toEqual([{ code: internal.padStart(13, '0'), is_internal: true, is_primary: true }]);
    expect(await find(internal)).toBe(productId);
  });
});

describe('conversão dos cadastros que já existiam', () => {
  it('ajusta para 13 dígitos; se o código cortado já existe, desativa ou troca por interno, sempre com um principal', async () => {
    // O bloco da migration que converte os cadastros, rodado aqui sobre códigos gravados à moda antiga.
    const migration = readFileSync(new URL('../migrations/0276_barcode_13_uppercase.sql', import.meta.url), 'utf8');
    const block = migration.slice(
      migration.indexOf('DO $$', migration.indexOf('DISABLE TRIGGER block_immutable_columns')),
      migration.indexOf('-- As conferências adiadas'),
    );
    expect(block).toMatch(/^DO \$\$[\s\S]+END;\n\$\$;\s*$/);
    expect(migration.slice(migration.indexOf('-- As conferências adiadas'))).toMatch(
      /^[^\n]*\n[^\n]*\nSET CONSTRAINTS ALL IMMEDIATE;\nSET CONSTRAINTS ALL DEFERRED;\nALTER TABLE product_barcode ENABLE TRIGGER block_immutable_columns;/);

    const unit = gtin();
    let box = gtin(14, '1789');
    while ((await ownerPool.query('SELECT app.is_valid_gtin($1) AS ok', [box.slice(1)])).rows[0].ok) box = gtin(14, '1789');
    const short = gtin(8);
    const taken = gtin();
    const second = gtin();
    const third = gtin();
    const [zeroed, boxed, eight, owner, alone, sameProduct, otherCode] = await Promise.all(
      [gtin(), gtin(), gtin(), taken, gtin(), gtin(), gtin()].map((code) => newProduct(code)));
    await asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [sameProduct, JSON.stringify({ code: second })]);
    await asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [otherCode, JSON.stringify({ code: third })]);
    const thirdOwner = await newProduct(gtin());
    const fourth = gtin();
    await asUser(a.admin, 'SELECT app.add_barcode($1, $2::jsonb)', [thirdOwner, JSON.stringify({ code: fourth })]);

    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query('ALTER TABLE product_barcode DISABLE TRIGGER block_immutable_columns');
      const legacy = (productId, code, internal = false) =>
        client.query('UPDATE product_barcode SET code = $2, is_internal = $3 WHERE product_id = $1 AND is_primary', [productId, code, internal]);
      await legacy(zeroed, `0${unit}`);
      await legacy(boxed, box);
      await legacy(eight, short);
      await legacy(alone, `9${taken}`, true); // cortado, é o código de outro produto; não tem outro código
      await legacy(sameProduct, `9${second}`, true); // cortado, é o outro código do mesmo produto
      await legacy(otherCode, `9${fourth}`, true); // cortado, é de outro produto; este tem outro código
      await client.query(block);
      // Todo produto continua com exatamente um código principal (a migration confere do mesmo jeito,
      // antes de reativar o gatilho).
      await client.query('SET CONSTRAINTS ALL IMMEDIATE');
      await client.query('ALTER TABLE product_barcode ENABLE TRIGGER block_immutable_columns');
      const active = async (productId) =>
        (await client.query(
          'SELECT code, is_internal, is_primary FROM product_barcode WHERE product_id = $1 AND deleted_at IS NULL ORDER BY is_primary DESC, code',
          [productId])).rows;
      expect(await active(zeroed)).toEqual([{ code: unit, is_internal: false, is_primary: true }]);
      expect(await active(boxed)).toEqual([{ code: box.slice(1), is_internal: true, is_primary: true }]);
      expect(await active(eight)).toEqual([{ code: short.padStart(13, '0'), is_internal: false, is_primary: true }]);
      expect(await active(owner)).toEqual([{ code: taken, is_internal: false, is_primary: true }]);
      const { rows: [{ code: productCode }] } = await client.query('SELECT code FROM product WHERE id = $1', [alone]);
      expect(await active(alone)).toEqual([{ code: String(productCode).padStart(13, '0'), is_internal: true, is_primary: true }]);
      expect(await active(sameProduct)).toEqual([{ code: second, is_internal: false, is_primary: true }]);
      expect(await active(otherCode)).toEqual([{ code: third, is_internal: false, is_primary: true }]);
      expect((await active(thirdOwner)).map((row) => row.code)).toContain(fourth);
      // Nada foi apagado: os códigos que saíram ficaram com exclusão lógica.
      const { rows: [{ removed }] } = await client.query(
        'SELECT count(*)::int AS removed FROM product_barcode WHERE product_id = ANY ($1) AND deleted_at IS NOT NULL', [[sameProduct, otherCode]]);
      expect(removed).toBe(2);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('texto em maiúscula', () => {
  it('cadastro: o nome do produto e o do usuário são gravados em maiúscula, com acento', async () => {
    const productId = await newProduct(gtin(), { displayName: `Ação pediátrica ${randomBytes(3).toString('hex')}` });
    const { rows: [product] } = await ownerPool.query('SELECT display_name FROM product WHERE id = $1', [productId]);
    expect(product.display_name).toMatch(/^AÇÃO PEDIÁTRICA [0-9A-F]{6}$/);

    const { rows: [user] } = await ownerPool.query(
      'INSERT INTO user_account (economic_group_id, name, email) VALUES ($1, $2, $3) RETURNING name, email',
      [a.group.id, 'João da Silva', `joao.${randomBytes(4).toString('hex')}@Exemplo.test`],
    );
    expect(user.name).toBe('JOÃO DA SILVA');
    // E-mail é campo técnico: não vai para maiúscula (o banco já o guarda em minúscula).
    expect(user.email).toMatch(/^joao\.[0-9a-f]{8}@exemplo\.test$/);
  });

  it('alteração: o texto novo vai em maiúscula', async () => {
    const productId = await newProduct(gtin());
    await ownerPool.query('UPDATE product SET display_name = $2 WHERE id = $1', [productId, 'dipirona gotas 20ml']);
    const { rows: [product] } = await ownerPool.query('SELECT display_name FROM product WHERE id = $1', [productId]);
    expect(product.display_name).toBe('DIPIRONA GOTAS 20ML');
  });

  it('registro antigo em minúscula não é reescrito quando outra coluna muda', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      // Como estava antes da regra: gravado sem o gatilho.
      await client.query('ALTER TABLE customer_group DISABLE TRIGGER a_uppercase_text');
      const { rows: [group] } = await client.query(
        'INSERT INTO customer_group (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `grupo antigo ${randomBytes(3).toString('hex')}`]);
      await client.query('ALTER TABLE customer_group ENABLE TRIGGER a_uppercase_text');
      await client.query('UPDATE customer_group SET updated_at = now() WHERE id = $1', [group.id]);
      expect((await client.query('SELECT name FROM customer_group WHERE id = $1', [group.id])).rows[0].name).toMatch(/^grupo antigo /);
      await client.query('UPDATE customer_group SET name = $2 WHERE id = $1', [group.id, 'grupo novo']);
      expect((await client.query('SELECT name FROM customer_group WHERE id = $1', [group.id])).rows[0].name).toBe('GRUPO NOVO');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });

  it('lançamento: o motivo digitado vai em maiúscula', async () => {
    const productId = await newProduct(gtin());
    await asUser(a.admin, 'SELECT app.set_product_price($1, $2, $3, $4)', [productId, null, 10, 'ajuste de tabela']);
    const { rows } = await ownerPool.query('SELECT reason FROM product_price WHERE product_id = $1', [productId]);
    expect(rows.map((r) => r.reason)).toEqual(['AJUSTE DE TABELA']);
  });

  it('os perfis iniciais do grupo nascem em maiúscula', async () => {
    const { rows } = await ownerPool.query('SELECT name FROM role WHERE economic_group_id = $1 AND system_key IS NOT NULL', [a.group.id]);
    expect(rows.length).toBeGreaterThan(0);
    for (const row of rows) expect(row.name).toBe(row.name.toUpperCase());
  });
});
