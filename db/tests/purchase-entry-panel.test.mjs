import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, ownerPool, randomRoot, postInvoice } from './helpers.mjs';

// Entrada de mercadoria em fluxo (EN-1): o painel com os cards, os problemas e as notas com todo o
// cabeçalho, só das filiais que a pessoa vê.

let a;
let b;
let manager;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  // Gerente só da filial 1 (vê as compras dela).
  manager = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Gerente do painel'])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [manager.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [manager.id, a.managerRole.id, a.branch1.id]);
});
afterAll(closePools);

const cnpj = () => branchCnpj(randomRoot(), 1);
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
const digestOf = (text) => createHash('sha1').update(text).digest('base64');
function invoice(barcode, overrides = {}) {
  const emitterCnpj = cnpj();
  const number = randomInt(1, 999_999_999);
  return {
    accessKey: accessKey(emitterCnpj, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
    purpose: 1, environment: 1, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
    destCnpj: a.branch1.cnpj, digest: digestOf(randomBytes(8)),
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DO PAINEL LTDA', state: 'SP' },
    totals: { products: '21.00', freight: '2.50', invoice: '23.50' },
    items: [{
      number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode, description: 'ITEM DO PAINEL', cfop: '6102',
      unit: 'CX', quantity: '2', unitPrice: '10.5', productsValue: '21.00', batches: [],
    }],
    ...overrides,
  };
}
const XML = '<nfeProc>conteúdo de teste</nfeProc>';
const SHA = createHash('sha256').update(XML).digest('hex');

/** Uma transação só, trocando entre usuário e rotina de download como a API faz. */
async function session(fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    const as = (userId) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [userId]);
    const worker = () => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
    await as(a.admin.id);
    await fn(client, { as, worker });
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}
const panel = (client, branch = null) => client.query('SELECT app.purchase_entry_panel($1) AS p', [branch]).then((r) => r.rows[0].p);
const importManual = (client, data) =>
  client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, false) AS id', [JSON.stringify(data), XML, SHA]).then((r) => r.rows[0].id);
const importDownloaded = (client, data) =>
  client.query('SELECT app.dfe_import_invoice($1, $2::jsonb, $3, $4, true) AS id', [a.branch1.id, JSON.stringify(data), XML, SHA]).then((r) => r.rows[0].id);
const product = async (client) => {
  const code = gtin();
  await client.query('SELECT app.create_product($1::jsonb)', [JSON.stringify({ displayName: `Produto ${code}`, barcode: code })]);
  return code;
};

describe('painel da entrada', () => {
  it('cards, problemas e notas com o cabeçalho completo', async () => {
    await session(async (client, { as, worker }) => {
      // Manual, produto não cadastrado: para entrada, sem confirmação e com produto a ligar.
      const unlinked = await importManual(client, invoice(null));
      // Baixada da Sefaz, produto já cadastrado: para entrada e confirmada, sem problema.
      const code = await product(client);
      await worker();
      const confirmed = await importDownloaded(client, invoice(code));
      // Resumo esperando ciência conta na pendência de autorização.
      const waiting = invoice(null);
      await client.query('SELECT app.dfe_record_summary($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
        accessKey: waiting.accessKey, emitterDocument: waiting.emitter.cnpj, emitterName: waiting.emitter.legalName,
        issuedAt: waiting.issuedAt, operationType: 1, total: '23.50', digest: waiting.digest, protocolNumber: waiting.protocolNumber, situation: 1,
      })]);
      await as(a.admin.id);
      // Entrada (não é compra): fica de fora dos cards, com o problema.
      const entry = await importManual(client, invoice(null, { operationType: 0 }));

      const p = await panel(client);
      expect(p.cards).toEqual({ for_entry: 2, confirmed: 1, authorization: 2, awaiting_summaries: 1 });
      expect(p.problems).toEqual({ unlinked: 1, unconfirmed: 1, mismatch: 0, issuer_cancelled: 0, not_postable: 1, checkin_divergent: 0, entry_error: 0 });
      const byId = Object.fromEntries(p.rows.map((row) => [row.id, row]));
      expect(byId[unlinked]).toMatchObject({
        for_entry: true, problems: ['unlinked', 'unconfirmed'], source: 'manual', confirmation: 'pending', item_count: 1, pending_count: 1,
        branch_name: a.branch1.name, series: 1, products_total: 21, freight_total: 2.5, invoice_total: 23.5, operation_type: 1, purpose: 1,
        protocol_number: '135260000000001', supplier_name: 'DISTRIBUIDORA DO PAINEL LTDA',
      });
      expect(byId[unlinked].access_key).toMatch(/^\d{44}$/);
      expect(byId[confirmed]).toMatchObject({ for_entry: true, problems: [], source: 'download', confirmation: 'confirmed', pending_count: 0 });
      expect(byId[entry]).toMatchObject({ for_entry: false, status: 'not_postable', problems: ['not_postable'] });
      // As para entrada vêm primeiro.
      expect(p.rows.findIndex((row) => row.id === entry)).toBeGreaterThan(p.rows.findIndex((row) => row.id === unlinked));
      // O XML do resumo chegou (importado): o resumo sai da pendência e a nota entra para entrada.
      await importManual(client, waiting);
      expect((await panel(client)).cards).toMatchObject({ for_entry: 3, awaiting_summaries: 0 });

      // XML diferente do autorizado vira o problema próprio (e continua na pendência de autorização).
      await worker();
      const tampered = invoice(null);
      await as(a.admin.id);
      const tamperedId = await importManual(client, tampered);
      await worker();
      await importDownloaded(client, { ...tampered, digest: digestOf('outro') });
      await as(a.admin.id);
      const after = await panel(client);
      expect(after.problems.mismatch).toBe(1);
      expect(after.rows.find((row) => row.id === tamperedId).problems).toEqual(['unlinked', 'mismatch']);
      expect(after.cards.authorization).toBe(2);

      // Lançada some dos cards e fica na lista, sem problema.
      await postInvoice(client, confirmed);
      const posted = await panel(client);
      expect(posted.cards).toMatchObject({ for_entry: 3, confirmed: 1 });
      expect(posted.rows.find((row) => row.id === confirmed)).toMatchObject({ status: 'posted', for_entry: false, problems: [] });
    });
  });

  it('só as filiais que a pessoa vê; a filtrada; outro grupo nada', async () => {
    await session(async (client, { as }) => {
      const first = await importManual(client, invoice(null));
      const second = await importManual(client, invoice(null, { destCnpj: a.branch2.cnpj }));
      expect((await panel(client)).rows.map((row) => row.id)).toEqual(expect.arrayContaining([first, second]));
      expect((await panel(client, a.branch2.id)).rows.map((row) => row.id)).toEqual([second]);
      // Quem só vê a filial 1.
      await as(manager.id);
      const own = await panel(client);
      expect(own.rows.map((row) => row.id)).toContain(first);
      expect(own.rows.map((row) => row.id)).not.toContain(second);
      // Outro grupo.
      await as(b.admin.id);
      const other = await panel(client);
      expect(other.rows.map((row) => row.id)).not.toContain(first);
      expect(other.cards.for_entry).toBe(0);
      // Sem permissão de compras: nada.
      await as(a.oneBranchUser.id);
      expect(await panel(client)).toMatchObject({ cards: { for_entry: 0 }, rows: [] });
    });
  });
});
