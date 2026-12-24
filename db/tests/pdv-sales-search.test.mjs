import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Consulta de vendas no PDV: vendas e orçamentos da filial do caixa, com filtros de período, tipo e
// situação, e o detalhe com itens, lotes, pagamentos, nota e devoluções. Só quem tem a permissão.

let a;
let operator;
let product;
let batchedProduct;
let batch;
const session = {};
let clockMs = Date.now();
let sequence = 0;
let number = randomInt(1000, 900000);

function uuidV7() {
  clockMs += 1;
  const bytes = randomBytes(16);
  bytes.writeUIntBE(clockMs, 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const key = () => Array.from({ length: 44 }, () => randomInt(10)).join('');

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
const withEnv = (client) => client.query("SELECT set_config('app.environment', 'homologation', true)");
const asUser = (user, sql, params) => run(async (c) => { await setUser(c, user.id); await withEnv(c); }, sql, params);
const asTerminal = (terminal, sql, params) => run(async (c) => { await setTerminal(c, terminal.id); await withEnv(c); }, sql, params);
async function push(terminal, kind, payload) {
  sequence += 1;
  const rows = await asTerminal(terminal, 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
    { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind, payload },
  ])]);
  const result = rows[0].r.results[0];
  expect(result.status, JSON.stringify(result)).toBe('applied');
  return result;
}
async function newSale(terminal = a.terminal1, { soldAt = new Date(), item = {}, model = '65' } = {}) {
  number += 1;
  const sale = {
    id: uuidV7(), number, cash_session_id: session[terminal.id], operator_id: operator.id, customer_id: null,
    sold_at: soldAt.toISOString(), fiscal_model: model,
    items: [{ id: uuidV7(), line: 1, product_id: product, barcode_id: null, quantity: 2, unit_price: 10, discount: 0, total: 20, batch_id: null, release: null, ...item }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 20, change: 0 }], subtotal: 20, discount_total: 0, total: 20,
  };
  await push(terminal, 'sale', sale);
  return sale;
}
async function authorize(sale, terminal = a.terminal1, overrides = {}) {
  const doc = {
    id: uuidV7(), sale_id: sale.id, series: 999, number: randomInt(1_000_001, 1_999_999), access_key: key(), environment: 2, emission_type: 1,
    status: 'authorized', protocol: `999${String(randomInt(1e9, 9e9)).padEnd(12, '0')}`, status_code: '100', reason: 'Autorizado (simulada)',
    xml: `<nfeProc versao="4.00">${'x'.repeat(200)}</nfeProc>`, emitted_at: new Date().toISOString(), authorized_at: new Date().toISOString(), simulated: true, ...overrides,
  };
  await push(terminal, 'nfce', doc);
  return doc;
}
async function quote(terminal = a.terminal1) {
  number += 1;
  const id = uuidV7();
  await push(terminal, 'quote', {
    id, number, seller_id: operator.id, customer_id: null, card_number: null, quoted_at: new Date().toISOString(),
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
    subtotal: 10, discount_total: 0, total: 10,
  });
  return id;
}

const day = () => ({ from: new Date(Date.now() - 3600_000).toISOString(), to: new Date(Date.now() + 3600_000).toISOString() });
const search = async (filter, user = a.admin, terminal = a.terminal1) =>
  (await asTerminal(terminal, 'SELECT app.pdv_sales_search($1, $2::jsonb) AS r', [user.id, JSON.stringify(filter)]))[0].r;
const detail = async (kind, id, user = a.admin, terminal = a.terminal1) =>
  (await asTerminal(terminal, 'SELECT app.pdv_sale_search_detail($1, $2, $3) AS r', [user.id, kind, id]))[0].r;
const idsOf = (result) => result.rows.map((r) => r.id);

let authorized;
let authorizedDoc;
let pending;
let canceled;
let returned;
let quoteId;
let otherBranch;
let batched;
let sameBranch;
let otherQuote;
let deletedQuote;
let terminal1b;

beforeAll(async () => {
  ({ a } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const { rows: [user] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${randomInt(1e6)}`]);
  for (const branch of [a.branch1, a.branch2]) {
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf('OPERADOR DE CAIXA'), branch.id]);
  }
  operator = user;
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto consulta ${randomInt(1e6)}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [product]);
  const barcode = gtin();
  batchedProduct = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto lote ${randomInt(1e6)}`, barcode })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [batchedProduct]);
  // Produto com controle de lote na filial e o lote gravado direto: a consulta só lê o lote do item.
  await ownerPool.query(
    'UPDATE product_branch_status SET tracks_batches = true WHERE product_id = $1 AND branch_id = $2 AND deleted_at IS NULL',
    [batchedProduct, a.branch1.id],
  );
  batch =(await ownerPool.query(
    "INSERT INTO product_batch (economic_group_id, branch_id, product_id, batch_number, expires_on) VALUES ($1, $2, $3, 'LT77', '2090-01-31') RETURNING id",
    [a.group.id, a.branch1.id, batchedProduct],
  )).rows[0].id;
  // Outro caixa da mesma filial.
  terminal1b = (await ownerPool.query(
    "INSERT INTO terminal (branch_id, name, profile, status, public_key) VALUES ($1, 'Caixa 1B', 'cashier', 'active', $2) RETURNING *",
    [a.branch1.id, `chave-${uuidV7()}`],
  )).rows[0];
  for (const terminal of [a.terminal1, a.terminal2, terminal1b]) {
    session[terminal.id] = uuidV7();
    await push(terminal, 'cash_session_open', { id: session[terminal.id], operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 0 });
  }

  authorized = await newSale();
  authorizedDoc = await authorize(authorized);
  pending = await newSale();
  canceled = await newSale();
  const canceledDoc = await authorize(canceled);
  await asUser(a.admin, 'SELECT app.fiscal_cancel_register($1, $2::jsonb)', [canceledDoc.id, JSON.stringify({
    reason: 'Teste de cancelamento na consulta', protocol: '999000000000001', status_code: '135',
    xml: `<procEventoNFe>${'x'.repeat(120)}</procEventoNFe>`, registered_at: new Date().toISOString(),
  })]);
  returned = await newSale();
  await authorize(returned);
  await push(a.terminal1, 'sale_return', {
    id: uuidV7(), number: number + 50, cash_session_id: session[a.terminal1.id], sale_id: returned.id, operator_id: operator.id, authorized_by: null,
    reason: 'Troca', destination: 'credit', returned_at: new Date().toISOString(),
    items: [{ id: uuidV7(), sale_item_id: returned.items[0].id, quantity: 1, amount: 10 }], total: 10,
  });
  batched = await newSale(a.terminal1, { item: { product_id: batchedProduct, batch_id: batch } });
  quoteId = await quote();
  otherBranch = await newSale(a.terminal2);
  otherQuote = await quote(a.terminal2);
  sameBranch = await newSale(terminal1b);
  deletedQuote = await quote();
  await ownerPool.query('UPDATE quote SET deleted_at = now() WHERE id = $1', [deletedQuote]);
});
afterAll(closePools);

describe('consulta de vendas no PDV', () => {
  it('lista vendas e orçamentos da filial com a situação, a nota e quem vendeu', async () => {
    const result = await search(day());
    expect(result.truncated).toBe(false);
    const ids = idsOf(result);
    for (const id of [authorized.id, pending.id, canceled.id, returned.id, batched.id, quoteId]) expect(ids).toContain(id);
    expect(ids).not.toContain(otherBranch.id);
    expect(ids).not.toContain(otherQuote);
    expect(ids).not.toContain(deletedQuote);
    expect(ids).toContain(sameBranch.id);
    const row = (id) => result.rows.find((r) => r.id === id);
    expect(row(authorized.id)).toMatchObject({
      kind: 'sale', type: 'nfce', status: 'authorized', total: 20, mine: true, terminal: 'CAIXA 1', payments: ['cash'],
      series: 999, number: authorizedDoc.number, document_status: 'authorized', simulated: true, operator_name: operator.name,
    });
    expect(row(sameBranch.id)).toMatchObject({ mine: false, terminal: 'CAIXA 1B' });
    expect(row(pending.id)).toMatchObject({ status: 'pending', series: null, simulated: false });
    expect(row(canceled.id)).toMatchObject({ status: 'canceled', document_status: 'canceled' });
    expect(row(returned.id)).toMatchObject({ status: 'returned' });
    expect(row(quoteId)).toMatchObject({ kind: 'quote', type: 'quote', status: 'open', total: 10, payments: null, seller_name: operator.name });
    // Mais recentes primeiro.
    const times = result.rows.map((r) => r.at);
    expect([...times].sort().reverse()).toEqual(times);
    // O outro caixa vê a mesma filial, sem o "mine".
    const other = await search(day(), a.admin, a.terminal2);
    expect(idsOf(other)).toContain(otherBranch.id);
    expect(other.rows.find((r) => r.id === otherBranch.id).mine).toBe(true);
    expect(idsOf(other)).not.toContain(authorized.id);
  });

  it('filtra por tipo, situação e período', async () => {
    expect(idsOf(await search({ ...day(), types: ['quote'] }))).toEqual([quoteId]);
    const nfce = idsOf(await search({ ...day(), types: ['nfce'] }));
    expect(nfce).toContain(authorized.id);
    expect(nfce).not.toContain(quoteId);
    expect(idsOf(await search({ ...day(), types: ['nfe'] }))).toEqual([]);
    // A situação vale para as vendas; os orçamentos saem só pelo tipo.
    const statuses = async (list) => (await search({ ...day(), types: ['nfce'], statuses: list })).rows.map((r) => r.id).sort();
    expect(await statuses(['canceled'])).toEqual([canceled.id]);
    expect(await statuses(['returned'])).toEqual([returned.id]);
    expect(await statuses(['authorized'])).toEqual([authorized.id]);
    expect(await statuses(['canceled', 'returned'])).toEqual([canceled.id, returned.id].sort());
    // Fora do período não aparece; o fim não entra.
    const at = new Date(authorized.sold_at);
    const before = { from: new Date(at.getTime() - 3600_000).toISOString(), to: at.toISOString() };
    expect(idsOf(await search(before))).not.toContain(authorized.id);
    expect(idsOf(await search({ from: at.toISOString(), to: new Date(at.getTime() + 1).toISOString() }))).toContain(authorized.id);
  });

  it('limite: as mais recentes primeiro e o aviso de que há mais', async () => {
    const all = await search(day());
    const page = await search({ ...day(), limit: 2 });
    expect(page.truncated).toBe(true);
    expect(page.rows.map((r) => r.id)).toEqual(all.rows.slice(0, 2).map((r) => r.id));
    expect(page.rows[0].at >= page.rows[1].at).toBe(true);
    expect((await search({ ...day(), limit: all.rows.length })).truncated).toBe(false);
    for (const limit of [0, 301, 'x']) {
      await expect(search({ ...day(), limit })).rejects.toSatisfy(hasCode('FA709'));
    }
  });

  it('recusa período invertido, maior que 31 dias e filtro desconhecido', async () => {
    const now = Date.now();
    const iso = (ms) => new Date(ms).toISOString();
    for (const filter of [
      { from: iso(now), to: iso(now) },
      { from: iso(now), to: iso(now - 1000) },
      { from: iso(now - 31 * 86400_000 - 1000), to: iso(now) },
      { ...day(), types: ['venda'] },
      { ...day(), statuses: ['pending'] },
      { to: iso(now) },
      { from: 'ontem', to: iso(now) },
    ]) {
      await expect(search(filter), JSON.stringify(filter)).rejects.toSatisfy(hasCode('FA709'));
    }
    // 31 dias certinhos ainda valem.
    expect((await search({ from: iso(now - 31 * 86400_000), to: iso(now) })).rows.length).toBeGreaterThan(0);
  });

  it('só com a permissão, do grupo e ativo', async () => {
    await expect(search(day(), operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(detail('sale', authorized.id, operator)).rejects.toSatisfy(hasCode('FA002'));
    await expect(search(day(), { id: null })).rejects.toSatisfy(hasCode('FA002'));
    // Administrador de outro grupo não consulta por este caixa.
    const { b } = await createFixtures();
    await expect(search(day(), b.admin)).rejects.toSatisfy(hasCode('FA002'));
    // Com a permissão dada ao perfil, consulta.
    const { rows: [role] } = await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Consulta PDV ${randomInt(1e6)}`]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'pdv.sales_search'", [role.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, role.id, a.branch1.id]);
    expect(idsOf(await search(day(), operator))).toContain(authorized.id);
    // Inativo, não.
    await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [operator.id]);
    try {
      await expect(search(day(), operator)).rejects.toSatisfy(hasCode('FA002'));
    } finally {
      await ownerPool.query('UPDATE user_account SET is_active = true WHERE id = $1', [operator.id]);
    }
    // A permissão nova nasce só no Administrador: nenhum perfil padrão a recebe.
    const { rows: granted } = await ownerPool.query(
      "SELECT r.name FROM role_permission rp JOIN role r ON r.id = rp.role_id JOIN permission p ON p.id = rp.permission_id WHERE p.code = 'pdv.sales_search' AND r.economic_group_id = $1 AND r.id <> $2",
      [a.group.id, role.id],
    );
    expect(granted).toEqual([]);
  });

  it('detalhe da venda: itens com o lote, pagamentos, nota e devoluções', async () => {
    const sold = await detail('sale', authorized.id);
    expect(sold).toMatchObject({
      kind: 'sale', code: expect.any(String), status: 'authorized', type: 'nfce', mine: true, total: 20, operator_name: operator.name,
      document: { series: 999, number: authorizedDoc.number, status: 'authorized', simulated: true, protocol: authorizedDoc.protocol, access_key: authorizedDoc.access_key },
      payments: [{ method: 'cash', amount: 20 }], returns: [],
    });
    expect(sold.items).toEqual([expect.objectContaining({ line: 1, quantity: 2, unit_price: 10, total: 20, returned_quantity: 0, batches: [] })]);

    const withBatch = await detail('sale', batched.id);
    expect(withBatch.items[0].batches).toEqual([{ batch_number: 'LT77', expires_on: '2090-01-31', ms_registration: null, quantity: 2 }]);
    expect(withBatch.document).toBeNull();
    expect(withBatch.status).toBe('pending');

    const back = await detail('sale', returned.id);
    expect(back.status).toBe('returned');
    expect(back.items[0].returned_quantity).toBe(1);
    expect(back.returns).toEqual([expect.objectContaining({ total: 10 })]);

    const gone = await detail('sale', canceled.id);
    expect(gone).toMatchObject({ status: 'canceled', document: { status: 'canceled' } });
    expect(gone.canceled_at).not.toBeNull();

    const quoted = await detail('quote', quoteId);
    expect(quoted).toMatchObject({ kind: 'quote', status: 'open', total: 10, payments: [], returns: [], seller_name: operator.name });
    expect(quoted.items).toEqual([expect.objectContaining({ quantity: 1, total: 10, batches: [] })]);
  });

  it('detalhe das filiais que a pessoa consulta e do tipo certo', async () => {
    // Outra loja do grupo, com a permissão lá: o detalhe abre e diz a loja.
    expect(await detail('sale', otherBranch.id)).toMatchObject({ mine: false, here: false, branch: a.branch2.name });
    expect(await detail('sale', authorized.id)).toMatchObject({ here: true, branch: a.branch1.name });
    await expect(detail('quote', authorized.id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(detail('sale', quoteId)).rejects.toSatisfy(hasCode('FA006'));
    await expect(detail('outro', authorized.id)).rejects.toSatisfy(hasCode('FA006'));
    expect((await detail('quote', otherQuote)).here).toBe(false);
    await expect(detail('quote', deletedQuote)).rejects.toSatisfy(hasCode('FA006'));
    expect((await detail('quote', otherQuote, a.admin, a.terminal2)).mine).toBe(true);
    expect((await detail('sale', otherBranch.id, a.admin, a.terminal2)).mine).toBe(true);
  });

  it('venda com NF-e sai como tipo nfe', async () => {
    const sale = await newSale(a.terminal1, { model: '55' });
    expect((await search({ ...day(), types: ['nfe'] })).rows.map((r) => r.id)).toEqual([sale.id]);
    expect((await detail('sale', sale.id)).type).toBe('nfe');
  });

  it('nota cancelada depois da devolução: a venda fica, mas aparece como cancelada', async () => {
    const sale = await newSale();
    const doc = await authorize(sale);
    await push(a.terminal1, 'sale_return', {
      id: uuidV7(), number: number + 70, cash_session_id: session[a.terminal1.id], sale_id: sale.id, operator_id: operator.id, authorized_by: null,
      reason: 'Troca', destination: 'credit', returned_at: new Date().toISOString(),
      items: [{ id: uuidV7(), sale_item_id: sale.items[0].id, quantity: 1, amount: 10 }], total: 10,
    });
    const [{ r }] = await asUser(a.admin, 'SELECT app.fiscal_cancel_register($1, $2::jsonb) AS r', [doc.id, JSON.stringify({
      reason: 'Teste de cancelamento depois da devolução', protocol: '999000000000002', status_code: '135',
      xml: `<procEventoNFe>${'x'.repeat(120)}</procEventoNFe>`, registered_at: new Date().toISOString(),
    })]);
    expect(r).toMatchObject({ sale_kept: 'FA749' });
    expect((await detail('sale', sale.id)).status).toBe('canceled');
    expect((await search({ ...day(), statuses: ['canceled'] })).rows.map((x) => x.id)).toContain(sale.id);
  });
});

describe('consulta de vendas: todas as lojas, reimpressão e cupom de conferência', () => {
  const reprint = async (id, user = a.admin, terminal = a.terminal1) =>
    (await asTerminal(terminal, 'SELECT app.pdv_sale_reprint($1, $2) AS r', [user.id, id]))[0].r;
  const coupon = async (id, user = a.admin, terminal = a.terminal1) =>
    (await asTerminal(terminal, 'SELECT app.pdv_sale_check_coupon($1, $2) AS r', [user.id, id]))[0].r;
  let branchOnly;

  beforeAll(async () => {
    // Pessoa com a permissão só na filial do caixa (está nas duas filiais).
    const { rows: [user] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Consulta ${randomInt(1e6)}`]);
    const { rows: [role] } = await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Só consulta ${randomInt(1e6)}`]);
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'pdv.sales_search'", [role.id]);
    for (const branch of [a.branch1, a.branch2]) await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
    branchOnly = user;
  });

  it('todas as lojas: entram as filiais do grupo em que a pessoa tem a permissão, com o nome da loja', async () => {
    const here = idsOf(await search(day()));
    expect(here).not.toContain(otherBranch.id);
    const all = await search({ ...day(), all_branches: true });
    expect(idsOf(all)).toEqual(expect.arrayContaining([authorized.id, otherBranch.id, otherQuote]));
    expect(all.rows.find((r) => r.id === otherBranch.id)).toMatchObject({ branch: a.branch2.name, here: false, mine: false });
    expect(all.rows.find((r) => r.id === authorized.id)).toMatchObject({ branch: a.branch1.name, here: true, mine: true });
    // Sem a permissão na outra filial, ela não entra (nem o detalhe abre).
    const limited = idsOf(await search({ ...day(), all_branches: true }, branchOnly));
    expect(limited).toContain(authorized.id);
    expect(limited).not.toContain(otherBranch.id);
    await expect(detail('sale', otherBranch.id, branchOnly)).rejects.toSatisfy(hasCode('FA006'));
    await expect(search({ ...day(), all_branches: 'talvez' })).rejects.toSatisfy(hasCode('FA709'));
  });

  it('reimpressão: a nota autorizada guardada na central, de qualquer caixa e loja permitida', async () => {
    const doc = await reprint(authorized.id);
    expect(doc).toMatchObject({
      sale_id: authorized.id, sale_code: expect.any(String), id: authorizedDoc.id, model: '65', series: 999, number: authorizedDoc.number,
      access_key: authorizedDoc.access_key, status: 'authorized', protocol: authorizedDoc.protocol, environment: 2, emission_type: 1,
      xml: authorizedDoc.xml, simulated: true,
    });
    expect(doc.emitted_at).toBeTruthy();
    // Venda de outra loja: a nota dela.
    const otherDoc = await authorize(otherBranch, a.terminal2);
    expect((await reprint(otherBranch.id)).access_key).toBe(otherDoc.access_key);
    await expect(reprint(otherBranch.id, branchOnly)).rejects.toSatisfy(hasCode('FA006'));
    // Cancelada ou sem nota autorizada: não reimprime.
    await expect(reprint(canceled.id)).rejects.toSatisfy(hasCode('FA345'));
    await expect(reprint(pending.id)).rejects.toSatisfy(hasCode('FA345'));
    // Sem a permissão ou venda que não existe.
    await expect(reprint(authorized.id, { id: uuidV7() })).rejects.toSatisfy(hasCode('FA002'));
    await expect(reprint(uuidV7())).rejects.toSatisfy(hasCode('FA006'));
  });

  it('cupom de conferência: loja, vendedor, CPF na nota e o código de cada item', async () => {
    const plain = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Só caixa ${randomInt(1e6)}`, barcode: gtin() })]))[0].id;
    // O único código de barras é o da caixa com 12: não serve para a quantidade em unidades.
    await ownerPool.query('UPDATE product_barcode SET fraction_quantity = 12 WHERE product_id = $1', [plain]);
    await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [plain]);
    number += 1;
    const sale = {
      id: uuidV7(), number, cash_session_id: session[a.terminal1.id], operator_id: operator.id, seller_id: operator.id, customer_id: null,
      sold_at: new Date().toISOString(), fiscal_model: '65',
      items: [
        { id: uuidV7(), line: 1, product_id: product, barcode_id: null, quantity: 3, unit_price: 10, discount: 0, total: 30, batch_id: null, release: null },
        { id: uuidV7(), line: 2, product_id: batchedProduct, barcode_id: null, quantity: 1, unit_price: 10, discount: 0, total: 10, batch_id: batch, release: null },
        { id: uuidV7(), line: 3, product_id: plain, barcode_id: null, quantity: 0.5, unit_price: 10, discount: 0, total: 5, batch_id: null, release: null },
      ],
      payments: [{ id: uuidV7(), method: 'cash', amount: 45, change: 0 }], subtotal: 45, discount_total: 0, total: 45,
    };
    await push(a.terminal1, 'sale', sale);
    await push(a.terminal1, 'sale_invoice_document', { sale_id: sale.id, document: '111.444.777-35' });
    const doc = await authorize(sale);
    const codes = Object.fromEntries((await ownerPool.query(
      "SELECT p.id, p.code::text AS code, (SELECT pb.code FROM product_barcode pb WHERE pb.product_id = p.id AND pb.deleted_at IS NULL ORDER BY pb.is_primary DESC LIMIT 1) AS barcode FROM product p WHERE p.id = ANY ($1)",
      [[product, batchedProduct, plain]],
    )).rows.map((r) => [r.id, r]));
    const { rows: [{ barcode: batchBarcode }] } = await ownerPool.query('SELECT barcode FROM product_batch WHERE id = $1', [batch]);
    const { rows: [seller] } = await ownerPool.query('SELECT code FROM user_account WHERE id = $1', [operator.id]);

    const result = await coupon(sale.id);
    expect(result).toMatchObject({
      sale_id: sale.id, sale_code: expect.any(String),
      company: { trade_name: expect.any(String) }, branch: { name: a.branch1.name }, terminal: { name: 'CAIXA 1' },
      document: { model: '65', series: 999, number: doc.number, status: 'authorized' },
      seller: { code: Number(seller.code), name: operator.name },
      invoice_document: '11144477735',
    });
    expect(result.items).toEqual([
      expect.objectContaining({ line: 1, product_id: product, quantity: 3, batch_number: null, scan_code: codes[product].barcode }),
      // Lote desta filial: o código do lote (29...).
      expect.objectContaining({ line: 2, product_id: batchedProduct, quantity: 1, batch_number: 'LT77', scan_code: batchBarcode }),
      // Sem código de barras de unidade: o código interno.
      expect.objectContaining({ line: 3, product_id: plain, quantity: 0.5, scan_code: codes[plain].code }),
    ]);
    expect(batchBarcode).toMatch(/^29\d{11}$/);
    // Pelo caixa de outra loja, o lote não é de lá: vai o código de barras do produto.
    const fromOther = await coupon(sale.id, a.admin, a.terminal2);
    expect(fromOther.items[1]).toMatchObject({ batch_number: 'LT77', scan_code: codes[batchedProduct].barcode });
    // Lote sem saldo não desce para o caixa: também vai o código de barras do produto.
    const { rows: [{ quantity: saved }] } = await ownerPool.query('SELECT quantity FROM stock_balance WHERE batch_id = $1', [batch]);
    await ownerPool.query('UPDATE stock_balance SET quantity = 0 WHERE batch_id = $1', [batch]);
    try {
      expect((await coupon(sale.id)).items[1]).toMatchObject({ batch_number: 'LT77', scan_code: codes[batchedProduct].barcode });
    } finally {
      await ownerPool.query('UPDATE stock_balance SET quantity = $2 WHERE batch_id = $1', [batch, saved]);
    }

    // Venda sem vendedor nem CPF: os campos vêm vazios.
    expect(await coupon(authorized.id)).toMatchObject({ seller: null, invoice_document: null });
    // Cancelada não tem cupom; outra loja sem permissão, nem acha.
    await expect(coupon(canceled.id)).rejects.toSatisfy(hasCode('FA346'));
    await expect(coupon(sale.id, branchOnly, a.terminal2)).rejects.toSatisfy(hasCode('FA002'));
    await expect(coupon(uuidV7())).rejects.toSatisfy(hasCode('FA006'));
  });
});

describe('registro da impressão dos comprovantes', () => {
  const printed = (saleId, fields = {}) => ({
    id: uuidV7(), sale_id: saleId, user_id: operator.id, piece: 'receipt', reprint: false, outcome: 'left', reason: null,
    printer: 'Térmica do balcão', printed_at: new Date(clockMs).toISOString(), ...fields,
  });
  const outcomeOf = async (id) => (await asUser(a.admin, 'SELECT id, print_outcome FROM app.list_sales($1)', [a.branch1.id])).find((r) => r.id === id).print_outcome;
  const unconfirmed = async () =>
    (await asUser(a.admin, "SELECT id FROM app.list_sales($1, NULL, NULL, NULL, NULL, 'unconfirmed')", [a.branch1.id])).map((r) => r.id);

  it('vale o último registro de cada comprovante; o problema aparece na lista, no filtro e no caixa', async () => {
    const sale = await newSale();
    expect(await outcomeOf(sale.id)).toBeNull();
    expect(await unconfirmed()).not.toContain(sale.id);

    await push(a.terminal1, 'sale_print', printed(sale.id, { outcome: 'stuck', reason: 'paper' }));
    expect(await outcomeOf(sale.id)).toBe('stuck');
    expect(await unconfirmed()).toContain(sale.id);
    const row = (await search(day())).rows.find((r) => r.id === sale.id);
    expect(row.print_outcome).toBe('stuck');

    // Reimpresso e saiu: deixa de ser problema. O cupom de conferência que falhou volta a ser.
    await push(a.terminal1, 'sale_print', printed(sale.id, { reprint: true }));
    expect(await outcomeOf(sale.id)).toBe('left');
    expect(await unconfirmed()).not.toContain(sale.id);
    await push(a.terminal1, 'sale_print', printed(sale.id, { piece: 'check', outcome: 'failed' }));
    expect(await outcomeOf(sale.id)).toBe('failed');

    const [{ p }] = await asUser(a.admin, 'SELECT app.sale_prints($1) AS p', [sale.id]);
    expect(p.map((r) => [r.piece, r.outcome, r.problem, r.reprint, r.reason])).toEqual([
      ['check', 'failed', true, false, null],
      ['receipt', 'left', false, true, null],
      ['receipt', 'stuck', true, false, 'paper'],
    ]);
    expect(p[0]).toMatchObject({ printer: 'Térmica do balcão', by: operator.name });
  });

  it('reimpressão em outra loja fica com o terminal de lá e aparece na venda; o mesmo registro não repete', async () => {
    const sale = await newSale();
    const event = printed(sale.id, { reprint: true });
    await push(a.terminal2, 'sale_print', event);
    await push(a.terminal2, 'sale_print', event);
    const { rows } = await ownerPool.query('SELECT branch_id, terminal_id FROM sale_print WHERE sale_id = $1', [sale.id]);
    expect(rows).toEqual([{ branch_id: a.terminal2.branch_id, terminal_id: a.terminal2.id }]);
    const [{ p }] = await asUser(a.admin, 'SELECT app.sale_prints($1) AS p', [sale.id]);
    expect(p).toHaveLength(1);
  });

  it('formato errado é conflito; venda que não está na central é ignorada; o registro não muda', async () => {
    const sale = await newSale();
    const send = async (payload) => {
      sequence += 1;
      const [{ r }] = await asTerminal(a.terminal1, 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
        { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind: 'sale_print', payload },
      ])]);
      return r.results[0];
    };
    for (const bad of [{ outcome: 'impresso' }, { piece: 'outro' }, { reason: 'sei la' }, { printer: '' }, { reprint: 'sim' }, { printed_at: 'ontem' }]) {
      expect((await send(printed(sale.id, bad))).status, JSON.stringify(bad)).toBe('conflict');
    }
    const lost = printed(uuidV7());
    expect((await send(lost)).status).toBe('applied');
    expect((await ownerPool.query('SELECT 1 FROM sale_print WHERE id = $1', [lost.id])).rows).toHaveLength(0);

    const event = printed(sale.id);
    await push(a.terminal1, 'sale_print', event);
    await expect(ownerPool.query("UPDATE sale_print SET outcome = 'failed' WHERE id = $1", [event.id])).rejects.toThrow();
  });
});
