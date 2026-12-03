import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Atualização do Catálogo: todo dia só o produto com estoque (e serviço); nota importada e volta ao
// estoque põem o produto na fila; a manual e a Plataforma atualizam todos.
let a;
let b;

async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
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
const asWorker = (sql, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'catalog', true)"), sql, params);
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const sql = (text, params) => ownerPool.query(text, params).then((r) => r.rows);
const digits = (n) => Array.from({ length: n }, () => randomInt(10)).join('');
function gtin() {
  const base = `789${digits(9)}`;
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey() {
  const base = `3526110${digits(36)}`;
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (2 + (i % 8)), 0);
  return `${base}${total % 11 < 2 ? 0 : 11 - (total % 11)}`;
}
const hash = () => randomBytes(32).toString('hex');

async function product({ group = a, taxType = null } = {}) {
  const id = String(randomInt(1, 999_999_999));
  const itemHash = hash();
  const sourceKey = `catalogo:${id}`;
  await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{ sourceKey, name: `Item ${id}`, barcodes: [], hash: itemHash, origin: '0' }])]);
  const [{ id: itemId }] = await sql('SELECT id FROM catalog_product WHERE source_key = $1', [sourceKey]);
  if (taxType) await sql('UPDATE catalog_product SET tax_type = $2 WHERE id = $1', [itemId, taxType]);
  const [{ id: productId }] = await asUser(group.admin, 'SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: `Produto ${id}`, barcode: gtin(), catalogProductId: itemId }),
  ]);
  return { id, sourceKey, itemHash, itemId, productId, group };
}
const balance = (p, quantity, branch = p.group.branch1) =>
  sql('INSERT INTO stock_balance (economic_group_id, branch_id, product_id, quantity) VALUES ($1, $2, $3, $4) RETURNING id', [p.group.group.id, branch.id, p.productId, quantity]).then((r) => r[0].id);
const setBalance = (id, quantity) => sql('UPDATE stock_balance SET quantity = $2 WHERE id = $1', [id, quantity]);
const requests = (p) => sql('SELECT * FROM catalog_refresh_request WHERE product_id = $1 ORDER BY created_at, id', [p.productId]);
const reasons = async (p) => (await requests(p)).map((r) => r.reason);
const claim = () => asWorker('SELECT * FROM app.catalog_refresh_claim(5000)');
const finish = (rows, result) => asWorker('SELECT app.catalog_refresh_finish($1, $2)', [rows.map((r) => r.request_id), result]);
const due = async (p) => (await asWorker('SELECT * FROM app.catalog_tax_due(1000)')).filter((r) => r.catalog_product_id === p.itemId);
/** Atende a fila inteira, para o próximo caso começar limpo. */
const drain = async (p) => { const mine = (await claim()); if (mine.length) await finish(mine, 'ok'); return mine.filter((r) => r.source_key === p.sourceKey); };
async function taxFetched(p, hoursAgo, status = 'ok') {
  await sql(`INSERT INTO catalog_tax_fetch (catalog_product_id, state, branch_id, item_hash, status, fetched_at)
             VALUES ($1, 'SP', $2, $3, $4, now() - make_interval(hours => $5))`, [p.itemId, p.group.branch1.id, p.itemHash, status, hoursAgo]);
}
async function invoice(productId, group = a) {
  const key = accessKey();
  const [{ id: supplier }] = await sql('SELECT app.supplier_for_invoice($1, $2::jsonb) AS id', [
    group.group.id, JSON.stringify({ cnpj: '11222333000181', legalName: 'Fornecedor' })]);
  const [{ id }] = await sql(
    `INSERT INTO purchase_invoice (economic_group_id, branch_id, supplier_id, access_key, series, number, issued_at, operation_type, purpose, environment,
       protocol_number, authorized_at, emitter_cnpj, emitter_name, products_total, invoice_total, status, digest, source, confirmation_required, confirmation)
     VALUES ($1, $2, $3, $4, 1, 1, now(), 1, 1, 2, $5, now(), $6, 'Fornecedor', 10, 10, 'review', $7, 'manual', false, 'pending') RETURNING id`,
    [group.group.id, group.branch1.id, supplier, key, digits(15), '11222333000181', randomBytes(20).toString('base64')]);
  return (await sql(
    `INSERT INTO purchase_invoice_item (economic_group_id, branch_id, invoice_id, item_number, supplier_code, description, cfop, unit, quantity, unit_price, products_value, product_id, match_source)
     VALUES ($1, $2, $3, 1, 'X1', 'Item', '5102', 'UN', 1, 10, 10, $4, $5) RETURNING id`,
    [group.group.id, group.branch1.id, id, productId, productId ? 'manual' : null]))[0].id;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await sql("UPDATE branch SET state = 'SP' WHERE id = ANY ($1)", [[a.branch1.id, a.branch2.id, b.branch1.id]]);
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_grupoa']);
});
afterAll(closePools);

describe('rotina do dia', () => {
  const hashes = async (trigger) => {
    const [{ s }] = await asWorker('SELECT app.catalog_sync_start($1, $2) AS s', [trigger, a.branch1.id]);
    await sql("UPDATE catalog_sync_run SET status = 'failed', finished_at = now() WHERE id = $1", [s.runId]);
    return s;
  };

  it('só o produto com estoque e o serviço; a manual leva todos', async () => {
    await sql("UPDATE catalog_sync_run SET started_at = now() - interval '2 days' WHERE status <> 'running'");
    const stocked = await product();
    const empty = await product();
    const negative = await product();
    const service = await product({ taxType: 'service' });
    await balance(stocked, 2, a.branch2);
    await balance(empty, 0);
    await balance(negative, -3);
    const daily = (await hashes('schedule')).hashes;
    expect(daily[stocked.sourceKey]).toBe(stocked.itemHash);
    expect(daily[service.sourceKey]).toBe(service.itemHash);
    expect(daily).not.toHaveProperty(empty.sourceKey);
    expect(daily).not.toHaveProperty(negative.sourceKey);
    const manual = (await hashes('manual')).hashes;
    for (const p of [stocked, empty, negative, service]) expect(manual[p.sourceKey]).toBe(p.itemHash);
  });

  it('a manual só aceita "sem mudança" em relação à manual anterior; a do dia, em relação à última', async () => {
    const add = (trigger, etag, ago) => sql(
      `INSERT INTO catalog_sync_run (trigger, branch_id, status, started_at, finished_at, etag) VALUES ($1, $2, 'updated', now() - $4::interval, now(), $3)`,
      [trigger, a.branch1.id, etag, ago]);
    await add('manual', 'etag-manual', '26 hours');
    await add('schedule', 'etag-dia', '25 hours');
    expect((await hashes('schedule')).etag).toBe('etag-dia');
    expect((await hashes('manual')).etag).toBe('etag-manual');
  });

  it('tributação: sem estoque só a primeira, a que mudou e a que falhou; com estoque renova todo dia', async () => {
    const p = await product();
    expect(await due(p)).toHaveLength(1);
    await taxFetched(p, 30);
    expect(await due(p)).toHaveLength(0);
    await sql("UPDATE catalog_tax_fetch SET status = 'failed', message = 'x' WHERE catalog_product_id = $1", [p.itemId]);
    expect(await due(p)).toHaveLength(1);
    await sql("UPDATE catalog_tax_fetch SET status = 'ok' WHERE catalog_product_id = $1", [p.itemId]);
    const id = await balance(p, 1);
    expect(await due(p)).toHaveLength(1);
    await setBalance(id, 0);
    expect(await due(p)).toHaveLength(0);
  });

  it('estoque de outro cliente com o mesmo item não conta para o grupo sem estoque', async () => {
    const p = await product();
    await taxFetched(p, 30);
    const [{ id }] = await asUser(b.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: 'B', barcode: gtin(), catalogProductId: p.itemId })]);
    await balance({ ...p, productId: id, group: b }, 5);
    expect(await due(p)).toHaveLength(0);
  });
});

describe('fila', () => {
  it('nota com item ligado, e item ligado depois, põem o produto na fila uma vez só', async () => {
    const p = await product();
    await invoice(p.productId);
    expect(await reasons(p)).toEqual(['purchase']);
    const item = await invoice(null);
    const other = await product();
    await sql("UPDATE purchase_invoice_item SET product_id = $2, match_source = 'manual' WHERE id = $1", [item, other.productId]);
    expect(await reasons(other)).toEqual(['purchase']);
    // Esperando: outra nota não repete. Feito hoje: também não. Depois de um dia: entra de novo.
    await invoice(p.productId);
    expect(await reasons(p)).toEqual(['purchase']);
    expect(await drain(p)).toHaveLength(1);
    await invoice(p.productId);
    expect(await reasons(p)).toHaveLength(1);
    await sql("UPDATE catalog_refresh_request SET finished_at = now() - interval '25 hours' WHERE product_id = $1", [p.productId]);
    await invoice(p.productId);
    expect(await reasons(p)).toHaveLength(2);
  });

  it('bloqueado, desvinculado e sem vínculo não entram', async () => {
    const blocked = await product();
    const detached = await product();
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [blocked.productId]);
    await asUser(a.admin, 'SELECT app.product_catalog_detach($1)', [detached.productId]);
    for (const p of [blocked, detached]) {
      await invoice(p.productId);
      await balance(p, 1);
      expect(await reasons(p)).toEqual([]);
    }
  });

  it('volta ao estoque: só quando não havia saldo em nenhuma filial; mesmo atualizado hoje', async () => {
    const p = await product();
    const one = await balance(p, 5);
    expect(await reasons(p)).toEqual(['stock']);
    await drain(p);
    await setBalance(one, 8);
    await setBalance(one, 3);
    const two = await balance(p, 4, a.branch2);
    expect(await reasons(p)).toHaveLength(1);
    await setBalance(one, 0);
    await setBalance(one, 2);
    expect(await reasons(p)).toHaveLength(1);
    await setBalance(one, -1);
    await setBalance(two, 0);
    await setBalance(one, 0);
    expect(await reasons(p)).toHaveLength(1);
    await setBalance(one, 1);
    expect(await reasons(p)).toEqual(['stock', 'stock']);
  });

  it('lotes somam: lote novo que não tira a filial do zero não conta', async () => {
    const p = await product();
    await balance(p, -5);
    const batch = async () => (await sql(
      "INSERT INTO product_batch (economic_group_id, branch_id, product_id, batch_number, expires_on) VALUES ($1, $2, $3, $4, current_date + 90) RETURNING id",
      [a.group.id, a.branch1.id, p.productId, `L${digits(6)}`]))[0].id;
    const add = async (q) => sql('INSERT INTO stock_balance (economic_group_id, branch_id, product_id, batch_id, quantity) VALUES ($1, $2, $3, $4, $5)', [a.group.id, a.branch1.id, p.productId, await batch(), q]);
    await add(3);
    expect(await reasons(p)).toEqual([]);
    await add(3);
    expect(await reasons(p)).toEqual(['stock']);
  });

  it('reserva com a chave do grupo; não reserva duas vezes; falha espera; saiu do Catálogo encerra', async () => {
    const p = await product();
    await drain(p);
    await invoice(p.productId);
    const [first] = await claim();
    expect(first).toMatchObject({ source_key: p.sourceKey, external_hash: p.itemHash, branch_id: a.branch1.id });
    expect(first.encrypted_key).toBeInstanceOf(Buffer);
    expect(await claim()).toEqual([]);
    // Em andamento: uma nova volta ao estoque não se perde.
    await balance(p, 1);
    expect(await reasons(p)).toEqual(['purchase', 'stock']);
    await finish([first], 'failed');
    const [failed] = await requests(p);
    expect(failed).toMatchObject({ status: 'pending', attempts: 1, locked_until: null });
    expect(failed.next_attempt_at.getTime()).toBeGreaterThan(Date.now() + 60_000);
    const second = await claim();
    expect(second).toHaveLength(1);
    await finish(second, 'not_found');
    expect((await requests(p)).map((r) => r.status)).toEqual(['pending', 'not_found']);
    await sql('UPDATE catalog_refresh_request SET next_attempt_at = now() WHERE id = $1', [first.request_id]);
    expect(await drain(p)).toHaveLength(1);
    expect((await requests(p)).map((r) => r.status)).toEqual(['ok', 'not_found']);
  });

  it('reserva vencida volta; produto que parou de seguir sai da fila; grupo sem chave espera', async () => {
    const p = await product();
    await drain(p);
    await invoice(p.productId);
    await claim();
    await sql("UPDATE catalog_refresh_request SET locked_until = now() - interval '1 minute' WHERE product_id = $1", [p.productId]);
    await asUser(a.admin, 'SELECT app.product_catalog_block($1)', [p.productId]);
    expect(await claim()).toEqual([]);
    expect((await requests(p))[0].status).toBe('skipped');
    const other = await product();
    await invoice(other.productId);
    await claim();
    await sql("UPDATE catalog_refresh_request SET locked_until = now() - interval '1 minute' WHERE product_id = $1", [other.productId]);
    expect(await drain(other)).toHaveLength(1);
    const noKey = await product({ group: b });
    await invoice(noKey.productId, b);
    expect(await claim()).toEqual([]);
    expect((await requests(noKey))[0]).toMatchObject({ status: 'pending', attempts: 0 });
  });

  it('atualizado: a tributação com mais de um dia volta à fila; a de hoje não', async () => {
    const old = await product();
    const fresh = await product();
    await taxFetched(old, 30);
    await taxFetched(fresh, 2);
    for (const p of [old, fresh]) await invoice(p.productId);
    await finish(await claim(), 'ok');
    expect(await due(old)).toHaveLength(1);
    expect(await due(fresh)).toHaveLength(0);
  });

  it('importação do histórico: durante, espera; no fim, entram os importados com estoque', async () => {
    const p = await product();
    const empty = await product();
    await drain(p);
    const [{ id: importId }] = await sql(
      "INSERT INTO document_import (economic_group_id, file_name, size_bytes, status, created_by, locked_until) VALUES ($1, 'x.zip', 10, 'processing', $2, now() + interval '30 minutes') RETURNING id",
      [a.group.id, a.admin.id]);
    const [{ id: sale }] = await sql(
      `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, protocol, subtotal, discount_total, total, xml)
       VALUES ($1, $2, $3, $4, '65', 1, 1, now(), $5, 10, 0, 10, repeat('x', 200)) RETURNING id`, [a.group.id, a.branch1.id, importId, digits(44), digits(15)]);
    for (const [i, x] of [p, empty].entries()) {
      await sql('INSERT INTO imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total) VALUES ($1, $2, $3, $4, 1, 5, 0, 5)', [a.group.id, sale, i + 1, x.productId]);
    }
    await balance(p, 3);
    expect(await reasons(p)).toEqual(['stock']);
    expect(await claim()).toEqual([]);
    await sql("UPDATE catalog_refresh_request SET status = 'skipped', finished_at = now() WHERE product_id = $1", [p.productId]);
    await sql("UPDATE document_import SET status = 'done', finished_at = now(), locked_until = NULL WHERE id = $1", [importId]);
    expect((await reasons(p)).at(-1)).toBe('import');
    expect(await reasons(empty)).toEqual([]);
    expect(await drain(p)).toHaveLength(1);
  });

  it('só a rotina usa a fila; só a Plataforma força a tributação de todos', async () => {
    await expect(asUser(a.admin, 'SELECT * FROM app.catalog_refresh_claim(1)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, "SELECT app.catalog_refresh_finish('{}', 'ok')")).rejects.toSatisfy(hasCode('FA002'));
    await expect(asWorker("SELECT app.catalog_refresh_finish('{}', 'x')")).rejects.toSatisfy(hasCode('FA005'));
    await expect(asUser(a.admin, 'SELECT app.catalog_refresh_all_taxes()')).rejects.toSatisfy(hasCode('FA002'));
    const p = await product();
    await taxFetched(p, 2);
    expect(await due(p)).toHaveLength(0);
    const [{ id }] = await sql("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma') RETURNING id", [a.group.id]);
    await sql('INSERT INTO platform_admin (user_id) VALUES ($1)', [id]);
    await asUser({ id }, 'SELECT app.catalog_refresh_all_taxes()');
    expect(await due(p)).toHaveLength(1);
  });
});
