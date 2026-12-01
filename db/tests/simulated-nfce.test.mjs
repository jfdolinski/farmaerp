import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Nota simulada da homologação (série 999, sem Sefaz): só entra fora da produção, pelo ambiente que a
// API informa em app.environment.

let a;
let operator;
let product;
let session;
let clockMs = Date.now();
let sequence = 0;
let saleNumber = randomInt(1000, 900000);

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
const XML = `<nfeProc versao="4.00">${'x'.repeat(200)}</nfeProc>`;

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
const withEnv = (client, environment) => client.query("SELECT set_config('app.environment', $1, true)", [environment]);
const asUser = (user, sql, params, environment = 'homologation') =>
  run(async (c) => { await setUser(c, user.id); await withEnv(c, environment); }, sql, params);
async function push(terminal, kind, payload, environment = 'homologation') {
  sequence += 1;
  const rows = await run(async (c) => { await setTerminal(c, terminal.id); await withEnv(c, environment); }, 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
    { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind, payload },
  ])]);
  return rows[0].r.results[0];
}
async function newSale() {
  saleNumber += 1;
  const id = uuidV7();
  const result = await push(a.terminal1, 'sale', {
    id, number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, barcode_id: null, quantity: 1, unit_price: 10, discount: 0, total: 10, batch_id: null, release: null }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 10, change: 0 }], subtotal: 10, discount_total: 0, total: 10,
  });
  expect(result.status).toBe('applied');
  return id;
}
const simulated = (saleId, overrides = {}) => ({
  id: uuidV7(), sale_id: saleId, series: 999, number: randomInt(1_000_001, 1_999_999), access_key: key(), environment: 2, emission_type: 1,
  status: 'authorized', protocol: `999${String(randomInt(1e9, 9e9)).padEnd(12, '0')}`, status_code: '100', reason: 'Autorizado (simulada)',
  xml: XML, emitted_at: new Date().toISOString(), authorized_at: new Date().toISOString(), simulated: true, ...overrides,
});
const document = (id) => ownerPool.query('SELECT * FROM fiscal_document WHERE id = $1', [id]).then((r) => r.rows[0]);
const fiscalStatus = (saleId) => ownerPool.query('SELECT fiscal_status, deleted_at FROM sale WHERE id = $1', [saleId]).then((r) => r.rows[0]);

beforeAll(async () => {
  ({ a } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const { rows: [user] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${randomInt(1e6)}`]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf('Operador de caixa'), a.branch1.id]);
  operator = user;
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto simulada ${randomInt(1e6)}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [product]);
  session = uuidV7();
  expect((await push(a.terminal1, 'cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 0 })).status).toBe('applied');
});
afterAll(closePools);

describe('nota simulada da homologação', () => {
  it('entra fora da produção: venda autorizada, série 999 sem mexer na série do terminal', async () => {
    const seriesBefore = (await ownerPool.query("SELECT series, last_used_number FROM terminal_fiscal_series WHERE terminal_id = $1 AND model = '65' AND deleted_at IS NULL", [a.terminal1.id])).rows;
    for (const environment of ['homologation', 'development']) {
      const saleId = await newSale();
      const doc = simulated(saleId);
      expect(await push(a.terminal1, 'nfce', doc, environment)).toMatchObject({ status: 'applied', code: null });
      expect(await document(doc.id)).toMatchObject({ simulated: true, series: 999, status: 'authorized', environment: 2 });
      expect((await fiscalStatus(saleId)).fiscal_status).toBe('authorized');
      // O Flow e as telas leem a simulada como as outras (a view mostra a marca).
      expect((await asUser(a.admin, 'SELECT simulated FROM v_fiscal_document WHERE id = $1', [doc.id]))[0].simulated).toBe(true);
    }
    const seriesAfter = (await ownerPool.query("SELECT series, last_used_number FROM terminal_fiscal_series WHERE terminal_id = $1 AND model = '65' AND deleted_at IS NULL", [a.terminal1.id])).rows;
    expect(seriesAfter).toEqual(seriesBefore);
  });

  it('na produção (ou sem ambiente) é recusada, e nem o dono do banco grava uma', async () => {
    for (const environment of ['production', '']) {
      const saleId = await newSale();
      expect(await push(a.terminal1, 'nfce', simulated(saleId), environment)).toMatchObject({ status: 'conflict', code: 'FA708' });
      expect((await fiscalStatus(saleId)).fiscal_status).toBe('pending');
    }
    const saleId = await newSale();
    const doc = simulated(saleId);
    await expect(ownerPool.query(
      `INSERT INTO fiscal_document (id, economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment,
         emission_type, status, protocol, xml, emitted_at, authorized_at, simulated)
       VALUES ($1, $2, $3, $4, $5, '65', 999, $6, $7, 2, 1, 'authorized', $8, $9, now(), now(), true)`,
      [doc.id, a.group.id, a.branch1.id, a.terminal1.id, saleId, doc.number, doc.access_key, doc.protocol, XML],
    )).rejects.toSatisfy(hasCode('FA708'));
  });

  it('a marca e a série andam juntas: série 999 é só da simulada, que é de homologação e de protocolo fictício', async () => {
    const cases = [
      { simulated: false },
      { protocol: '412345678901234' },
      { environment: 1 },
    ];
    for (const overrides of cases) {
      const saleId = await newSale();
      expect(await push(a.terminal1, 'nfce', simulated(saleId, overrides)), JSON.stringify(overrides)).toMatchObject({ status: 'conflict', code: 'FA735' });
    }
    // Simulada fora da série 999 também não.
    const real = (await ownerPool.query("SELECT series FROM terminal_fiscal_series WHERE terminal_id = $1 AND model = '65' AND deleted_at IS NULL", [a.terminal1.id])).rows[0].series;
    const saleId = await newSale();
    expect(await push(a.terminal1, 'nfce', simulated(saleId, { series: real }))).toMatchObject({ status: 'conflict', code: 'FA735' });
    // Série 999 sem a marca, gravada direto: a constraint recusa (a série é só da simulada).
    const direct = await newSale();
    const plain = simulated(direct);
    await expect(ownerPool.query(
      `INSERT INTO fiscal_document (id, economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment,
         emission_type, status, protocol, xml, emitted_at, authorized_at)
       VALUES ($1, $2, $3, $4, $5, '65', 999, $6, $7, 2, 1, 'authorized', $8, $9, now(), now())`,
      [plain.id, a.group.id, a.branch1.id, a.terminal1.id, direct, plain.number, plain.access_key, plain.protocol, XML],
    )).rejects.toSatisfy(hasCode('FA708'));
    // A marca não muda depois.
    const ok = await newSale();
    const doc = simulated(ok);
    await push(a.terminal1, 'nfce', doc);
    await expect(ownerPool.query('UPDATE fiscal_document SET simulated = false WHERE id = $1', [doc.id])).rejects.toSatisfy(hasCode('FA104'));
  });

  it('cancelamento registrado com protocolo fictício desfaz a venda', async () => {
    const saleId = await newSale();
    const doc = simulated(saleId);
    await push(a.terminal1, 'nfce', doc);
    const [context] = await asUser(a.admin, "SELECT * FROM app.fiscal_action_context($1, 'cancel')", [doc.id]);
    expect(context).toMatchObject({ model: '65', series: 999 });
    const [{ r }] = await asUser(a.admin, 'SELECT app.fiscal_cancel_register($1, $2::jsonb) AS r', [doc.id, JSON.stringify({
      reason: 'Teste de cancelamento da nota simulada', protocol: '999000000000001', status_code: '135',
      xml: `<procEventoNFe>${'x'.repeat(120)}</procEventoNFe>`, registered_at: new Date().toISOString(),
    })]);
    expect(r).toBeTruthy();
    expect(await document(doc.id)).toMatchObject({ status: 'canceled', simulated: true });
    expect((await fiscalStatus(saleId)).deleted_at).not.toBeNull();
  });
});
