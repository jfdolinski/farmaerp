import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, ownerPool, postInvoice, randomRoot, setUser } from './helpers.mjs';

// Rotinas que mexem em muitos registros, com milhares de produtos e cadastros "sujos", como os de uma
// loja de verdade: fabricante próprio, código interno, código repetido no Catálogo, item pendente,
// sem preço, sem NCM. Rotina em lote nova entra aqui antes de ser publicada.

const PRODUCTS = 5000;
/** Itens do Catálogo que a loja não tem: o de verdade é bem maior que o cadastro da loja. */
const OTHER_ITEMS = 40_000;
/** A API corta em 60 segundos; a máquina do CI e a base da loja são mais lentas e maiores que aqui. */
const LIMIT_MS = 15_000;

let a;
let platform;
/** Produto de cada posição (n de 0 a PRODUCTS - 1) e o item do Catálogo com o código dele. */
let products;

async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    await client.query("SELECT set_config('statement_timeout', $1, true)", [String(LIMIT_MS)]);
    const { rows } = await client.query(sql, params);
    // O que fica para o fim da transação (constraints adiadas) também conta.
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
/**
 * Pior caminho: com as estatísticas atrasadas (logo depois de uma carga), o Postgres procura produto por
 * produto. Com índice continua rápido; sem índice, cada produto percorre o Catálogo inteiro.
 */
const worstPlan = (c) => c.query("SELECT set_config('enable_hashjoin', 'off', true), set_config('enable_mergejoin', 'off', true)");
const asWorker = (worker, sql, params, plan = () => {}) =>
  run(async (c) => {
    await c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]);
    await plan(c);
  }, sql, params);
const asUser = (user, sql, params, plan = () => {}) =>
  run(async (c) => {
    await setUser(c, user.id);
    await plan(c);
  }, sql, params);

/** EAN-13 da posição, com o dígito certo. */
function gtin(n) {
  const base = `7899${String(n).padStart(8, '0')}`;
  const total = [...base].reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 1 : 3), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

// Situação de cada produto pela posição; o resto (5 a 9) é o cadastro normal.
const OWN_MANUFACTURER = 0;
const NO_ITEM = 1;
const REPEATED = 2;
const PENDING = 3;
const REMOVED_PRODUCT = 4;
const kindOf = (n) => n % 10;
// Código em dois itens: o Catálogo deixa com o mais novo, e o produto vincula a ele.
const links = (n) => ![NO_ITEM, PENDING, REMOVED_PRODUCT].includes(kindOf(n));

const linkedPositions = async () =>
  (await ownerPool.query('SELECT id FROM product WHERE id = ANY ($1) AND catalog_product_id IS NOT NULL', [products])).rows
    .map((r) => products.indexOf(r.id)).sort((x, y) => x - y);
const expectedLinks = () => products.map((_, n) => n).filter(links);

beforeAll(async () => {
  ({ a } = await createFixtures());
  await asUser(a.admin, 'SELECT app.set_branch_catalog_key($1, $2, $3)', [a.branch1.id, randomBytes(48), 'cat_abc12']);
  platform = (await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma volume') RETURNING id", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);

  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, a.admin.id);
    products = (await client.query(
      `WITH added AS (
         INSERT INTO product (economic_group_id, display_name, own_manufacturer)
         SELECT $1, CASE WHEN n % 7 = 0 THEN '  Prod. "volume" 100% ' || n || ' c/ açúcar & cafeína' ELSE 'Volume ' || n END,
                CASE WHEN n % 10 = $3 THEN 'Fabricante digitado ' || n % 50 END
           FROM generate_series(0, $2::int - 1) n ORDER BY n
         RETURNING id, code)
       SELECT id FROM added ORDER BY code`, [a.group.id, PRODUCTS, OWN_MANUFACTURER])).rows.map((r) => r.id);
    await client.query(
      `INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary, is_internal)
       SELECT $1, u.id, u.code, true, false FROM unnest($2::uuid[], $3::text[]) u (id, code)`,
      [a.group.id, products, products.map((_, n) => gtin(n))]);
    await client.query('COMMIT');
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
  await ownerPool.query('UPDATE product SET deleted_at = now() WHERE id = ANY ($1)', [products.filter((_, n) => kindOf(n) === REMOVED_PRODUCT)]);
  const others = Array.from({ length: OTHER_ITEMS }, (_, n) => gtin(PRODUCTS + n));
  await ownerPool.query(
    `WITH item AS (
       INSERT INTO catalog_product (source_key, name)
       SELECT 'catalogo:' || (900000000 + u.n), 'Outro item ' || u.n FROM unnest($1::text[]) WITH ORDINALITY u (code, n)
       RETURNING id, source_key)
     INSERT INTO catalog_product_barcode (catalog_product_id, code)
     SELECT item.id, u.code FROM unnest($1::text[]) WITH ORDINALITY u (code, n)
       JOIN item ON item.source_key = 'catalogo:' || (900000000 + u.n)`, [others]);
  await ownerPool.query('ANALYZE product, product_barcode, catalog_product, catalog_product_barcode');
}, 180_000);
afterAll(closePools);

describe('rotinas em lote com milhares de produtos e cadastros sujos', () => {
  it('sincronização do Catálogo: grava todos os itens', async () => {
    const item = (n, suffix, extra = {}) => ({
      sourceKey: `catalogo:${800_000_000 + n * 2 + suffix}`, name: `Item ${n}`, barcodes: [gtin(n)], pending: kindOf(n) === PENDING,
      hash: randomBytes(32).toString('hex'), images: [], manufacturer: n % 3 === 0 ? `Laboratório ${n % 50}` : null, ...extra,
    });
    const items = products.flatMap((_, n) =>
      kindOf(n) === NO_ITEM ? [] : kindOf(n) === REPEATED ? [item(n, 0), item(n, 1)] : [item(n, 0)]);
    for (let start = 0; start < items.length; start += 500) {
      const [{ r }] = await asWorker('catalog', 'SELECT app.catalog_sync_apply($1::jsonb) AS r', [JSON.stringify(items.slice(start, start + 500))]);
      expect(r.failures).toEqual([]);
    }
    await ownerPool.query('ANALYZE catalog_product, catalog_product_barcode');
  }, 120_000);

  it('vínculo da rotina do dia', async () => {
    const [{ r }] = await asWorker('catalog', 'SELECT app.catalog_sync_start($1, $2) AS r', ['manual', a.branch1.id]);
    await asWorker('catalog', 'SELECT app.catalog_auto_link($1)', [r.runId], worstPlan);
    // Rodada aberta impediria a de outro arquivo de teste.
    await asWorker('catalog', 'SELECT app.catalog_sync_finish($1, $2::jsonb, NULL)', [r.runId, JSON.stringify({ status: 'unchanged', items: 0, changed: 0, failed: 0 })]);
    expect(await linkedPositions()).toEqual(expectedLinks());
  }, 60_000);

  it('refazer vínculos: vincula quem tem um item só, inclusive com fabricante próprio, e repete sem erro', async () => {
    const relink = async () => (await asUser(platform, 'SELECT app.catalog_relink($1) AS r', [a.group.id], worstPlan))[0].r;
    await relink();
    expect(await linkedPositions()).toEqual(expectedLinks());
    // De novo, agora com milhares para desvincular antes.
    expect((await relink()).unlinked).toBe(expectedLinks().length);
    expect(await linkedPositions()).toEqual(expectedLinks());
  }, 60_000);

  it('planilha de produtos: primeira e última página, com e sem filtro', async () => {
    const live = products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT).length;
    for (const [filters, offset] of [[{}, 0], [{}, live - 50], [{ q: 'acucar' }, 0]]) {
      const [{ s }] = await asUser(a.admin, 'SELECT app.product_sheet($1::jsonb, $2, $3, $4, $5) AS s', [JSON.stringify(filters), 'name', false, offset, 50]);
      expect(s.items).toHaveLength(50);
    }
  }, 60_000);

  it('planilha de produtos: grava 200 linhas de uma vez', async () => {
    const ids = products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT).slice(0, 200);
    const [{ rows }] = await asUser(a.admin, 'SELECT app.product_sheet_rows($1) AS rows', [ids]);
    const items = rows.map((row, n) => ({ id: row.id, version: String(row.version), changes: { displayName: `Volume gravado ${n}` }, was: { price: row.price, status: row.status } }));
    const [{ r }] = await asUser(a.admin, 'SELECT app.save_product_sheet($1::jsonb, $2) AS r', [JSON.stringify(items), null]);
    expect(r.errors ?? []).toEqual([]);
    const saved = await ownerPool.query("SELECT count(*)::int AS n FROM product WHERE id = ANY ($1) AND display_name LIKE 'VOLUME GRAVADO %'", [ids]);
    expect(saved.rows[0].n).toBe(200);
  }, 60_000);

  it('busca, curva ABC e painel', async () => {
    expect((await asUser(a.admin, 'SELECT * FROM app.search_products($1, 50)', ['volume'])).length).toBe(50);
    await asUser(a.admin, 'SELECT app.product_abc_recalculate_now($1)', [a.branch1.id]);
    await asWorker('dashboard', 'SELECT app.refresh_dashboard()');
  }, 60_000);

  it('sugestão de compra: todos os produtos em duas filiais, também no pior caminho', async () => {
    const live = products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT).length;
    await ownerPool.query(
      'INSERT INTO product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum) SELECT $1, b, p, 5, 10 FROM unnest($2::uuid[]) b CROSS JOIN unnest($3::uuid[]) p',
      [a.group.id, [a.branch1.id, a.branch2.id], products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT)]);
    for (const plan of [() => {}, worstPlan]) {
      for (const basis of ['minimum', 'sales', 'all']) {
        const [{ r }] = await asUser(a.admin, 'SELECT app.purchase_suggestion_list($1::jsonb) AS r', [JSON.stringify({ branches: [a.branch1.id, a.branch2.id], basis })], plan);
        if (basis !== 'sales') {
          expect(r.total).toBeGreaterThanOrEqual(live * 2);
          expect(r.lines).toHaveLength(1000);
        }
      }
      const [{ c }] = await asUser(a.admin, 'SELECT app.purchase_suggestion_list($1::jsonb) AS c',
        [JSON.stringify({ branches: [a.branch1.id, a.branch2.id], basis: 'all', curves: ['none'], ignoreNegative: true })], plan);
      expect(c.lines).toHaveLength(1000);
      const [{ s }] = await asUser(a.admin, "SELECT app.stock_shelf_products($1, '{}'::jsonb) AS s", [a.branch1.id], plan);
      expect(s.products).toHaveLength(500);
      const [{ m }] = await asUser(a.admin, 'SELECT app.stock_minmax_settings($1) AS m', [a.branch1.id], plan);
      expect(m.gaps.noCurve + m.gaps.noCategory + m.gaps.noDays + m.gaps.ready).toBeGreaterThanOrEqual(live);
      const [{ o }] = await asUser(a.admin, 'SELECT app.purchase_suggestion_options() AS o', [], plan);
      expect(o.manufacturers.length).toBeGreaterThan(0);
    }
  }, 120_000);

  it('análise de preço: todos os produtos com estoque da filial, também no pior caminho', async () => {
    const live = products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT);
    await ownerPool.query(
      `INSERT INTO stock_balance (economic_group_id, branch_id, product_id, quantity) SELECT $1, $2, p, 5 FROM unnest($3::uuid[]) p
         ON CONFLICT DO NOTHING`, [a.group.id, a.branch2.id, live]);
    await ownerPool.query('INSERT INTO product_price (economic_group_id, product_id, price) SELECT $1, p, 10 FROM unnest($2::uuid[]) p', [a.group.id, live]);
    // Sem isto, o Postgres segue contando os poucos preços de antes da carga até a rotina dele passar.
    await ownerPool.query('ANALYZE product_price');
    for (const plan of [() => {}, worstPlan]) {
      const [{ r }] = await asUser(a.admin, 'SELECT app.price_analysis($1) AS r', [a.branch2.id], plan);
      expect(r.rows).toHaveLength(live.length);
      expect(r.rows[0].price).not.toBeNull();
    }
  }, 60_000);

  it('troca da loja referência com preço e custo próprios em todos os produtos', async () => {
    const live = products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT);
    await ownerPool.query('INSERT INTO product_price (economic_group_id, product_id, branch_id, price) SELECT $1, p, $2, 11 FROM unnest($3::uuid[]) p',
      [a.group.id, a.branch2.id, live]);
    await ownerPool.query('INSERT INTO product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost) SELECT $1, p, $2, 50, 5.5 FROM unnest($3::uuid[]) p',
      [a.group.id, a.branch2.id, live]);
    await ownerPool.query('ANALYZE product_price, product_pricing');
    for (const [branch, plan] of [[a.branch2, () => {}], [a.branch1, worstPlan]]) {
      await asUser(a.admin, 'SELECT app.set_price_reference($1)', [branch.id], plan);
      const { rows: [r] } = await ownerPool.query(
        'SELECT count(*)::int AS n FROM unnest($1::uuid[]) p WHERE app.effective_price(p, $2) = 11 AND app.effective_price(p, $3) = 10', [live, a.branch2.id, a.branch1.id]);
      expect(r.n).toBe(live.length);
    }
  }, 120_000);

  it('movimentações de um produto com 20 mil movimentos', async () => {
    const product = products[5];
    await ownerPool.query(
      `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason, occurred_at)
       SELECT $1, $2, $3, 'adjustment', 1, 'volume', now() - n * interval '1 minute' FROM generate_series(1, 20000) n`, [a.group.id, a.branch1.id, product]);
    const [{ r }] = await asUser(a.admin, 'SELECT app.product_stock_movements($1, NULL, NULL, 19800, 200) AS r', [product]);
    expect(r.total).toBe(20000);
    expect(r.items).toHaveLength(200);
    expect(r.items.at(-1).balance).toBe(1);
  }, 120_000);

  it('plaquinhas: lista e conferência com 9999 na filial', async () => {
    await ownerPool.query(
      "INSERT INTO quote_card (economic_group_id, branch_id, number, seen_at) SELECT $1, $2, n, now() - interval '30 days' FROM generate_series(1, 9999) n",
      [a.group.id, a.branch1.id]);
    // Cada plaquinha com três orçamentos antigos, já vencidos.
    await ownerPool.query(
      `INSERT INTO quote (economic_group_id, branch_id, terminal_id, number, code, seller_id, card_number, status, quoted_at, expires_at, subtotal, discount_total, total)
       SELECT $1, $2, $3, n, 'O1-' || lpad(n::text, 6, '0'), $4, 1 + n % 9999, 'expired', now() - (1 + n % 20) * interval '1 day' - interval '1 hour',
              now() - (1 + n % 20) * interval '1 day', 10, 0, 10 FROM generate_series(1, 29997) n`,
      [a.group.id, a.branch1.id, a.terminal1.id, a.admin.id]);
    const [{ list }] = await asUser(a.admin, 'SELECT app.quote_cards($1) AS list', [a.branch1.id]);
    expect(list.filter((c) => c.state === 'not_returned')).toHaveLength(9999);
    const typed = Array.from({ length: 5000 }, (_, n) => n + 1);
    const [{ preview }] = await asUser(a.admin, 'SELECT app.preview_quote_card_check($1, $2) AS preview', [a.branch1.id, typed]);
    expect(preview.missing).toHaveLength(4999);
    const [{ done }] = await asUser(a.admin, 'SELECT app.confirm_quote_card_check($1, $2, $3) AS done', [a.branch1.id, typed, preview.missing.map((m) => m.id)]);
    expect(done).toEqual({ checked: 5000, lost: 4999 });
  }, 120_000);

  it('novo desconto em lote: 500 produtos de uma vez', async () => {
    const { rows } = await ownerPool.query('SELECT id FROM product WHERE economic_group_id = $1 AND deleted_at IS NULL LIMIT 500', [a.group.id]);
    expect(rows).toHaveLength(500);
    const list = rows.map(({ id }, n) => ({
      line: n + 1, level: 'product', targetId: id, kind: 'buy_x_pay_y', buyQuantity: 3, payQuantity: 2,
      stacking: 'exclusive', branchId: a.branch1.id, start: '2026-01-01', end: '2099-12-30',
    }));
    const [{ r }] = await asUser(a.admin, 'SELECT app.create_discount_rules($1, $2::jsonb) AS r', ['Lote grande', JSON.stringify(list)]);
    expect(r).toEqual({ created: 500, errors: [] });
  });

  it('prorrogar: 200 descontos de uma vez, com 5 mil cadastrados', async () => {
    const { rows } = await ownerPool.query(
      `INSERT INTO discount_rule (economic_group_id, branch_id, name, kind, level, product_id, promo_price, stacking, valid_from, valid_to)
       SELECT p.economic_group_id, $2, 'VOLUME', 'promotion', 'product', p.id, 1, 'exclusive', now() - interval '1 day', now() + interval '1 day'
         FROM product p WHERE p.economic_group_id = $1 AND p.deleted_at IS NULL LIMIT 5000 RETURNING id`, [a.group.id, a.branch1.id]);
    await ownerPool.query('ANALYZE discount_rule');
    expect(rows.length).toBeGreaterThan(200);
    try {
      const list = rows.slice(0, 200).map(({ id }) => ({ id, end: '2099-12-30' }));
      const [{ r }] = await asUser(a.admin, 'SELECT app.extend_discount_rules($1::jsonb) AS r', [JSON.stringify(list)]);
      expect(r).toEqual({ extended: 200, renewed: 0, errors: [] });
      const [{ e }] = await asUser(a.admin, 'SELECT app.discounts_ending() AS e');
      // Os 200 prorrogados já saíram do aviso.
      expect([e.total, e.rows.length]).toEqual([rows.length - 200, 10]);
    } finally {
      await ownerPool.query('UPDATE discount_rule SET deleted_at = now() WHERE id = ANY($1::uuid[])', [rows.map((r) => r.id)]);
    }
  });

  it('etiquetas: mil produtos de uma vez, com o preço anterior e o desconto de cada um', async () => {
    const ids = products.filter((_, n) => kindOf(n) > REMOVED_PRODUCT).slice(0, 1000);
    const [{ x }] = await asUser(a.admin, 'SELECT app.label_products($1, $2::jsonb) AS x', [a.branch1.id, JSON.stringify({ source: 'ids', ids })]);
    expect(x.items).toHaveLength(1000);
    expect(x.items[0].data).toMatchObject({ 'branch.name': a.branch1.name });
    expect(x.items[0].data).toHaveProperty(['product.previous_price']);
  });

  it('metas automáticas: 100 vendedores e 6 mil vendas na base', async () => {
    const own = async (sql, params) => (await ownerPool.query(sql, params)).rows;
    const [{ id: role }] = await own("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'BALCONISTA'", [a.group.id]);
    const sellers = (await own("INSERT INTO user_account (economic_group_id, name) SELECT $1, 'Vendedor volume ' || n FROM generate_series(1, 100) n RETURNING id", [a.group.id])).map((r) => r.id);
    await own('INSERT INTO user_branch (user_id, branch_id) SELECT u, $2 FROM unnest($1::uuid[]) u', [sellers, a.branch1.id]);
    await own('INSERT INTO user_role (user_id, role_id, branch_id) SELECT u, $2, $3 FROM unnest($1::uuid[]) u', [sellers, role, a.branch1.id]);
    const [{ id: session }] = await own(
      `INSERT INTO cash_session (economic_group_id, branch_id, terminal_id, opened_by, opened_at, opening_float)
       VALUES ($1, $2, $3, $4, '2025-01-01T12:00:00Z', 0) RETURNING id`, [a.group.id, a.branch1.id, a.terminal1.id, a.admin.id]);
    // Fevereiro de 2025, 28 dias: a data é fixa, para a conta não depender do dia do teste.
    const sales = (await own(
      `INSERT INTO sale (economic_group_id, branch_id, terminal_id, cash_session_id, number, code, sold_by, sold_at, subtotal, discount_total, total)
       SELECT $1, $2, $3, $4, n, '1-' || lpad(n::text, 6, '0'), ($5::uuid[])[1 + n % 100], '2025-02-01T15:00:00Z'::timestamptz + (n % 28) * interval '1 day', 20, 0, 20
         FROM generate_series(1, 6000) n RETURNING id`, [a.group.id, a.branch1.id, a.terminal1.id, session, sellers])).map((r) => r.id);
    await own(
      `INSERT INTO sale_item (economic_group_id, sale_id, line, product_id, quantity, unit_price, total)
       SELECT $1, s.id, l, ($3::uuid[])[1 + (s.n * l) % 1000], 1, 10, 10 FROM unnest($2::uuid[]) WITH ORDINALITY s (id, n) CROSS JOIN generate_series(1, 2) l`,
      [a.group.id, sales, products]);
    await asWorker('dashboard', 'SELECT app.refresh_dashboard()');
    await asUser(a.admin, 'SELECT app.save_goal_growth($1::jsonb)', [JSON.stringify({ network: { revenue: 10, sales: 5, avg_ticket: 5, items_per_sale: 5 } })]);
    const [{ x }] = await asWorker('goals', 'SELECT app.goal_run_due($1::timestamptz) AS x', ['2025-03-01T07:00:00Z']);
    // Quatro indicadores da filial e de cada vendedor.
    expect(x.changed).toBeGreaterThanOrEqual(404);
    const [{ sheet }] = await asUser(a.admin, "SELECT app.goal_sheet('2025-03-01', NULL) AS sheet");
    expect(sheet.rows.filter((r) => r.goals.revenue?.automatic)).toHaveLength(101);
    // O acompanhamento no Painel, no mês com as vendas.
    const [{ panel }] = await asUser(a.admin, "SELECT app.dashboard_goal_indicators('2025-02-01', '{}'::jsonb) AS panel");
    expect(panel.rows.filter((r) => r.seller_id && r.indicators.sales.achieved === 60)).toHaveLength(100);
  }, 120_000);

  it('exportação de XML: 30 mil notas de um mês, página a página', async () => {
    const own = async (sql, params) => (await ownerPool.query(sql, params)).rows;
    const [{ id: importId }] = await own(
      "INSERT INTO document_import (economic_group_id, file_name, size_bytes, created_by) VALUES ($1, 'VOLUME.ZIP', 1000, $2) RETURNING id", [a.group.id, a.admin.id]);
    // Outubro de 2024 tem as notas do mês; em volta dele, mais 30 mil de outros meses, que não entram.
    await own(
      `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml)
       SELECT $1, $2, $3, '3524101234567800019965001' || lpad(n::text, 9, '0') || '1' || lpad(n::text, 9, '0'), '65', 1, n,
              CASE WHEN n <= 30000 THEN timestamptz '2024-10-01T12:00:00Z' + (n % 31) * interval '1 day' ELSE timestamptz '2024-01-01T12:00:00Z' + (n % 270) * interval '1 day' END,
              10, 0, 10, 0, '<nfeProc>' || repeat('<det>ITEM</det>', 20) || n || '</nfeProc>'
         FROM generate_series(1, 60000) n`, [a.group.id, a.branch1.id, importId]);
    const [{ id }] = await asUser(a.admin, "SELECT app.xml_export_request($1, $2, '2024-10-01', '2024-10-31', ARRAY['imported']) AS id", [a.company.id, a.branch1.id]);
    let job = null;
    for (let i = 0; i < 50 && job?.id !== id; i += 1) [{ job }] = await asWorker('xml_export', 'SELECT app.xml_export_claim() AS job');
    expect(job.id).toBe(id);
    let total = 0;
    let after = null;
    for (;;) {
      // Cada página dentro do limite de tempo, do começo ao fim.
      const [{ page }] = await asWorker('xml_export', 'SELECT app.xml_export_page($1, $2, $3, 500) AS page', [id, 'imported_sale', after]);
      total += page.length;
      if (page.length < 500) break;
      after = page.at(-1).id;
    }
    expect(total).toBe(30000);
    await asWorker('xml_export', 'SELECT app.xml_export_finish($1, $2, 1, 1)', [id, total]);
    const [{ list }] = await asUser(a.admin, 'SELECT app.xml_export_list() AS list');
    expect(list.exports[0]).toMatchObject({ id, status: 'done', documents: 30000 });
  }, 180_000);

  it('entrada de mercadoria: nota de 300 itens da mesma família de preço e um ano de notas no painel', async () => {
    // Chave de acesso com o dígito certo (modelo 55, série 1).
    const accessKey = (emitter, number) => {
      const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
      let total = 0;
      let weight = 2;
      for (let i = base.length - 1; i >= 0; i -= 1) {
        total += (base.charCodeAt(i) - 48) * weight;
        weight = weight === 9 ? 2 : weight + 1;
      }
      return `${base}${total % 11 < 2 ? 0 : 11 - (total % 11)}`;
    };
    const emitter = branchCnpj(randomRoot(), 1);
    // 300 produtos de cadastro normal, todos na mesma família de preço (como fica quando a pessoa
    // duplica o cadastro na entrada: a cópia entra na família da origem).
    const positions = products.map((_, n) => n).filter((n) => kindOf(n) >= 5).slice(0, 300);
    const [{ family }] = await asUser(a.admin, "SELECT app.create_product_group('price_family', $1) AS family", [`Família volume ${randomInt(1e9)}`]);
    await ownerPool.query('UPDATE product SET price_family_id = $1 WHERE id = ANY ($2)', [family, positions.map((n) => products[n])]);
    const number = randomInt(1, 999_999_999);
    const data = {
      accessKey: accessKey(emitter, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
      purpose: 1, environment: 2, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
      destCnpj: a.branch1.cnpj, emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA VOLUME LTDA', state: 'SP' },
      totals: { products: (300 * 21).toFixed(2), invoice: (300 * 21).toFixed(2) },
      items: positions.map((n, index) => ({
        number: index + 1, supplierCode: `VOL-${n}`, barcode: gtin(n), description: `ITEM VOLUME ${n}`, ncm: '30049099',
        cfop: '6102', unit: 'CX', quantity: '2.0000', unitPrice: '10.5', productsValue: '21.00', batches: [],
      })),
    };
    const xml = '<nfeProc>volume</nfeProc>';
    // Importar, conferir e lançar: cada passo dentro do limite de tempo.
    const client = await appPool.connect();
    let id;
    try {
      await client.query('BEGIN');
      await setUser(client, a.admin.id);
      await client.query("SELECT set_config('statement_timeout', $1, true)", [String(LIMIT_MS)]);
      ({ rows: [{ id }] } = await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
        JSON.stringify(data), xml, createHash('sha256').update(xml).digest('hex')]));
      await postInvoice(client, id);
      await client.query('COMMIT');
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }

    // O que a tela da nota carrega, cada consulta dentro do limite.
    const [{ n: items }] = await asUser(a.admin, 'SELECT count(*)::int AS n FROM app.purchase_invoice_items($1)', [id]);
    expect(items).toBe(300);
    await asUser(a.admin, 'SELECT * FROM app.purchase_invoice_posting($1)', [id]);
    await asUser(a.admin, 'SELECT app.purchase_checkin($1), app.purchase_payable($1), app.purchase_invoice_operations($1), app.purchase_invoice_extra($1)', [id]);
    // Preços: os 300 produtos entram (primeira entrada) e a família vem uma vez só. Repetida em cada
    // linha, a resposta passava de 17 MB e do tempo limite da retaguarda.
    const [{ p: prices }] = await asUser(a.admin, 'SELECT app.purchase_price_update($1) AS p', [id]);
    expect(prices.items).toHaveLength(300);
    expect(prices.items[0].family).toEqual({ id: family, name: expect.any(String), key: `${family}:${a.branch1.id}` });
    expect(Object.keys(prices.families)).toEqual([`${family}:${a.branch1.id}`]);
    expect(prices.families[`${family}:${a.branch1.id}`]).toHaveLength(300);
    expect(JSON.stringify(prices).length).toBeLessThan(1_000_000);
    const [{ p: pending }] = await asUser(a.admin, 'SELECT app.pending_purchase_prices() AS p');
    expect(pending.items.length).toBeGreaterThanOrEqual(300);
    expect(JSON.stringify(pending).length).toBeLessThan(1_500_000);
    // Aplicar um preço na família inteira: os 300 produtos, lidos do cadastro.
    const [{ r }] = await asUser(a.admin, 'SELECT app.apply_purchase_prices($1, $2::jsonb) AS r',
      [id, JSON.stringify([{ product_id: prices.items[0].product_id, price: 19.9, family: true }])]);
    expect(r.applied).toBe(300);

    // Painel da entrada com um ano de notas nas duas filiais (12 mil; perto de 3 mil nos últimos 90 dias).
    const [{ id: supplier }] = (await ownerPool.query('SELECT supplier_id AS id FROM purchase_invoice WHERE id = $1', [id])).rows;
    const keys = Array.from({ length: 12_000 }, (_, n) => accessKey(emitter, 500_000 + n));
    await ownerPool.query(
      `INSERT INTO purchase_invoice (economic_group_id, branch_id, supplier_id, access_key, series, number, issued_at, operation_type, purpose,
                                     environment, protocol_number, authorized_at, emitter_cnpj, emitter_name, products_total, invoice_total,
                                     status, confirmation, confirmed_at, created_at)
       SELECT $1, CASE WHEN u.n % 2 = 0 THEN $2::uuid ELSE $3::uuid END, $4, u.key, 1, 500000 + u.n, now() - (u.n % 365) * interval '1 day', 1, 1,
              2, '135260000000001', now() - (u.n % 365) * interval '1 day', $5, 'DISTRIBUIDORA VOLUME LTDA', 100, 100,
              CASE WHEN u.n % 100 = 0 THEN 'review' ELSE 'posted' END, 'confirmed', now(), now() - (u.n % 365) * interval '1 day'
         FROM unnest($6::text[]) WITH ORDINALITY u (key, n)`, [a.group.id, a.branch1.id, a.branch2.id, supplier, emitter, keys]);
    await ownerPool.query('ANALYZE purchase_invoice');
    const [{ panel }] = await asUser(a.admin, 'SELECT app.purchase_entry_panel(NULL) AS panel');
    // As notas em revisão aparecem todas; das outras, só as dos últimos 90 dias.
    expect(panel.cards.for_entry).toBeGreaterThanOrEqual(120);
    expect(panel.rows.length).toBeGreaterThan(2500);
    expect(panel.rows.length).toBeLessThan(4000);
    // Preços pendentes com as 12 mil notas no período: só as notas que mudaram custo são montadas.
    const [{ p: later }] = await asUser(a.admin, 'SELECT app.pending_purchase_prices() AS p', [], worstPlan);
    expect(later.items.length).toBe(pending.items.length - 1);
    const [{ panel: one }] = await asUser(a.admin, 'SELECT app.purchase_entry_panel($1) AS panel', [a.branch2.id], worstPlan);
    expect(one.rows.every((row) => row.branch_id === a.branch2.id)).toBe(true);

    // Entrada confiável: outra nota dos mesmos 300 produtos, com um ano de lançamentos do fornecedor.
    await ownerPool.query(
      `INSERT INTO purchase_invoice_event (economic_group_id, branch_id, invoice_id, kind, user_id, created_at)
       SELECT i.economic_group_id, i.branch_id, i.id, 'posted', $2, i.created_at FROM purchase_invoice i
        WHERE i.supplier_id = $1 AND i.status = 'posted' AND i.id <> $3`, [supplier, a.admin.id, id]);
    // Dez dessas notas ganham os itens da primeira: o fornecedor e os 300 produtos chegam a 10 entradas.
    await ownerPool.query(
      `INSERT INTO purchase_invoice_item (economic_group_id, branch_id, invoice_id, item_number, supplier_code, barcode, description, ncm, cfop,
                                          unit, quantity, unit_price, products_value, product_id, product_supplier_id, barcode_id, match_source,
                                          posted_fraction)
       SELECT n.economic_group_id, n.branch_id, n.id, it.item_number, it.supplier_code, it.barcode, it.description, it.ncm, it.cfop,
              it.unit, it.quantity, it.unit_price, it.products_value, it.product_id, it.product_supplier_id, it.barcode_id, it.match_source,
              it.posted_fraction
         FROM (SELECT * FROM purchase_invoice WHERE supplier_id = $1 AND status = 'posted' AND id <> $2 ORDER BY created_at DESC LIMIT 10) n
        CROSS JOIN purchase_invoice_item it WHERE it.invoice_id = $2`, [supplier, id]);
    await ownerPool.query('ANALYZE purchase_invoice_event');
    await ownerPool.query('ANALYZE purchase_invoice_item');
    const again = { ...data, number: number === 1 ? 2 : number - 1 };
    again.accessKey = accessKey(emitter, again.number);
    const importer = await appPool.connect();
    let reviewId;
    try {
      await importer.query('BEGIN');
      await setUser(importer, a.admin.id);
      ({ rows: [{ id: reviewId }] } = await importer.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
        JSON.stringify(again), xml, createHash('sha256').update(xml).digest('hex')]));
      await importer.query('COMMIT');
    } catch (error) {
      await importer.query('ROLLBACK');
      throw error;
    } finally {
      importer.release();
    }
    const [{ t: trust }] = await asUser(a.admin, 'SELECT app.purchase_invoice_trust($1) AS t', [reviewId]);
    expect(trust).toMatchObject({ trusted: true, products: 300, products_ok: 300 });
    const [{ panel: withTrust }] = await asUser(a.admin, 'SELECT app.purchase_entry_panel(NULL) AS panel');
    expect(withTrust.rows.find((row) => row.id === reviewId).trusted).toBe(true);
  }, 240_000);

  it('recálculo do custo: mil produtos com fracionamento corrigido e 12 compras depois do erro', async () => {
    const chosen = products.slice(0, 1000);
    const { rows: [{ id: item }] } = await ownerPool.query('SELECT id FROM purchase_invoice_item ORDER BY id LIMIT 1');
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const insert = (columns, values, tail) => client.query(
        `INSERT INTO product_cost (economic_group_id, branch_id, product_id, purchase_invoice_item_id, ${columns})
         SELECT $1, $2, p.id, $3, ${values} FROM unnest($4::uuid[]) AS p(id) ${tail}`, [a.group.id, a.branch2.id, item, chosen]);
      const base = 'average_cost, previous_cost, stock_before, entry_quantity, entry_cost, created_at';
      await insert(base, "60, NULL, 0, 10, 60, now() - interval '100 days'", '');
      await insert(base, "50, 60, 10 + 5 * g.n, 5, 3, now() - interval '99 days' + g.n * interval '1 day'", 'CROSS JOIN generate_series(0, 11) AS g(n) ORDER BY p.id, g.n');
      await insert(`${base}, reversal_of`, '1, 50, 70, -10, 60, now(), c.id',
        'JOIN product_cost c ON c.product_id = p.id AND c.branch_id = $2 AND c.previous_cost IS NULL AND c.entry_cost = 60');
      await insert(base, '1, 1, 60, 300, 2, now()', '');
      const started = Date.now();
      const { rows: [{ n }] } = await client.query('SELECT app.restate_corrected_product_costs() AS n');
      expect(Date.now() - started).toBeLessThan(LIMIT_MS);
      expect(n).toBeGreaterThanOrEqual(1000);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  }, 120_000);

  it('notas importadas: prévia de mil produtos em 12 notas e reprocessamento de uma lista inteira', async () => {
    const chosen = products.filter((_, n) => kindOf(n) !== REMOVED_PRODUCT).slice(0, 1000);
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await setUser(client, a.admin.id);
      const one = async (sql, params) => (await client.query(sql, params)).rows[0].id;
      const supplier = await one("INSERT INTO supplier (economic_group_id, cnpj, legal_name) VALUES ($1, $2, 'Importada volume') RETURNING id",
        [a.group.id, branchCnpj(randomRoot(), 1)]);
      const job = await one("INSERT INTO document_import (economic_group_id, file_name, size_bytes, received_bytes, status, created_by) VALUES ($1, 'v.zip', 1, 1, 'done', $2) RETURNING id",
        [a.group.id, a.admin.id]);
      await client.query(
        `INSERT INTO product_supplier (economic_group_id, product_id, supplier_id, supplier_code, fraction_quantity)
         SELECT $1, p.id, $2, 'V' || p.n, 10 FROM unnest($3::uuid[]) WITH ORDINALITY AS p(id, n)`, [a.group.id, supplier, chosen]);
      await client.query(
        `INSERT INTO imported_stock_note (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, kind, own_issued,
                                          supplier_id, total, xml)
         SELECT $1, $2, $3, '3526' || lpad(($5::bigint * 100 + g)::text, 40, '0'), '55', 1, g, now() - interval '200 days' + g * interval '1 day',
                'purchase', false, $4, 1, repeat('x', 100) FROM generate_series(1, 12) g`,
        [a.group.id, a.branch2.id, job, supplier, randomInt(1e9)]);
      await client.query(
        `INSERT INTO imported_stock_note_item (economic_group_id, note_id, line, product_id, supplier_code, note_quantity, quantity, total, unit_cost)
         SELECT n.economic_group_id, n.id, (p.n - 1) % 990 + 1, p.id, 'V' || p.n, 2, 2, 60, 30
           FROM imported_stock_note n CROSS JOIN unnest($2::uuid[]) WITH ORDINALITY AS p(id, n)
          WHERE n.supplier_id = $1 AND p.n <= 990 ORDER BY n.emitted_at, p.n`, [supplier, chosen]);
      await client.query(
        `INSERT INTO stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, reason, imported_stock_item_id, created_at)
         SELECT n.economic_group_id, n.branch_id, i.product_id, 'import', i.quantity, n.emitted_at, 'Nota importada', i.id, now() - interval '100 days'
           FROM imported_stock_note n JOIN imported_stock_note_item i ON i.note_id = n.id WHERE n.supplier_id = $1`, [supplier]);
      await client.query(
        `INSERT INTO product_cost (economic_group_id, branch_id, product_id, average_cost, stock_before, entry_quantity, entry_cost, imported_stock_item_id, created_at)
         SELECT n.economic_group_id, n.branch_id, i.product_id, 30, 0, 2, 30, i.id, now() - interval '100 days' + n.number * interval '1 minute'
           FROM imported_stock_note n JOIN imported_stock_note_item i ON i.note_id = n.id WHERE n.supplier_id = $1 ORDER BY n.number`, [supplier]);
      let started = Date.now();
      const { rows: [{ p }] } = await client.query('SELECT app.imported_fraction_preview() AS p');
      expect(Date.now() - started).toBeLessThan(LIMIT_MS);
      expect(p.total).toBeGreaterThanOrEqual(990);
      // 1.500 itens por vez: 125 produtos de 12 notas.
      expect(p.rows).toHaveLength(125);
      started = Date.now();
      const { rows: [{ r }] } = await client.query('SELECT app.reprocess_imported_fractions($1::jsonb, $2) AS r', [
        JSON.stringify(p.rows.map((row) => ({ linkId: row.link_id, branchId: row.branch_id, fraction: row.fraction }))), 'Volume']);
      expect(Date.now() - started).toBeLessThan(LIMIT_MS);
      expect(r).toMatchObject({ items: 1500, notes: 12 });
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  }, 120_000);
});
