import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

const cnpj = () => branchCnpj(randomRoot(), 1);
function accessKey(emitter = cnpj(), number = randomInt(1, 999_999_999), model = '55') {
  const base = `352611${emitter}${model}001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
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
function invoice(key, overrides = {}) {
  const emitterCnpj = key.slice(6, 20);
  return {
    accessKey: key, series: 1, number: Number(key.slice(25, 34)), issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
    purpose: 1, environment: 1, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
    destCnpj: a.branch1.cnpj, digest: digestOf(randomBytes(8)),
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DA CHAVE LTDA', state: 'SP' },
    totals: { products: '21.00', invoice: '21.00' },
    items: [{
      number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode: null, description: 'ITEM PELA CHAVE', cfop: '6102',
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
    const as = (userId) => client.query(
      `SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)`, [userId],
    );
    const worker = () => client.query(`SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)`);
    await as(a.admin.id);
    await fn(client, { as, worker });
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const certificate = (client, branch, validTo = '2030-01-01T00:00:00Z') =>
  client.query('SELECT app.set_branch_certificate($1, $2::jsonb, $3, $4)', [
    branch.id,
    JSON.stringify({
      subjectName: 'EMPRESA TESTE:' + branch.cnpj, cnpj: branch.cnpj, validFrom: '2025-01-01T00:00:00Z', validTo,
      fingerprint: randomBytes(32).toString('hex'),
    }),
    Buffer.from('pfx selado'), Buffer.from('senha selada'),
  ]);
const record = (client, branch, data) =>
  client.query('SELECT app.dfe_record_summary($1, $2::jsonb) AS id', [branch.id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const summary = (key, overrides = {}) => ({
  accessKey: key, emitterDocument: key.slice(6, 20), emitterName: 'DISTRIBUIDORA DO RESUMO LTDA', issuedAt: '2026-11-20T10:00:00-03:00',
  operationType: 1, total: '21.00', digest: digestOf(randomBytes(8)), protocolNumber: '135260000000001', situation: 1, ...overrides,
});
const importDownloaded = (client, branch, data) =>
  client.query('SELECT app.dfe_import_invoice($1, $2::jsonb, $3, $4, true) AS id', [branch.id, JSON.stringify(data), XML, SHA]).then((r) => r.rows[0].id);
const check = (client, branch, key) =>
  client.query('SELECT app.check_goods_receipt_key($1, $2) AS r', [branch.id, key]).then((r) => r.rows[0].r);
const register = (client, id, branch, keys, volumes) =>
  client.query('SELECT app.register_goods_receipt($1, $2, $3, $4) AS r', [id, branch.id, keys, volumes]).then((r) => r.rows[0].r);
const uuid = (client) => client.query('SELECT uuidv7() AS id').then((r) => r.rows[0].id);

describe('recebimento de notas na loja', () => {
  it('confere a chave: permissão, formato, filial de destino e nota cancelada', async () => {
    await session(async (client, { as, worker }) => {
      const key = accessKey(cnpj(), 4321);
      // Nota que o sistema não conhece: número, série e emitente saem da chave.
      expect(await check(client, a.branch1, key.replace(/(.{4})/g, '$1 ').trim())).toEqual({
        accessKey: key, known: false, supplierName: null, emitterCnpj: key.slice(6, 20), number: 4321, series: 1, total: null, issuedAt: null,
        hasXml: false, volumes: null,
      });
      const wrongDigit = `${key.slice(0, 43)}${(Number(key[43]) + 1) % 10}`;
      await expectCode(client, () => check(client, a.branch1, wrongDigit), 'FA646');
      await expectCode(client, () => check(client, a.branch1, accessKey(cnpj(), 1, '65')), 'FA646');
      await expectCode(client, () => check(client, a.branch1, null), 'FA646');
      // Sem a permissão de receber, e filial de outra rede.
      await as(a.oneBranchUser.id);
      await expectCode(client, () => check(client, a.branch1, key), 'FA002');
      await as(a.admin.id);
      await expectCode(client, () => check(client, b.branch1, key), 'FA006');
      // O resumo da Sefaz diz de quem é a nota.
      await worker();
      await record(client, a.branch1, summary(key));
      const cancelled = accessKey();
      await record(client, a.branch1, summary(cancelled, { situation: 3 }));
      await as(a.admin.id);
      expect(await check(client, a.branch1, key)).toMatchObject({ known: true, supplierName: 'DISTRIBUIDORA DO RESUMO LTDA', total: 21 });
      await expectCode(client, () => check(client, a.branch2, key), 'FA569');
      await expectCode(client, () => check(client, a.branch1, cancelled), 'FA570');
      // Com o XML no sistema vale a filial da nota.
      const imported = accessKey();
      await worker();
      await importDownloaded(client, a.branch1, invoice(imported));
      await as(a.admin.id);
      expect(await check(client, a.branch1, imported)).toMatchObject({ known: true, supplierName: 'DISTRIBUIDORA DA CHAVE LTDA' });
      await expectCode(client, () => check(client, a.branch2, imported), 'FA569');
    });
  });

  it('registra as notas e os volumes, começa a busca das que faltam e não recebe duas vezes', async () => {
    await session(async (client, { as, worker }) => {
      const known = accessKey();
      const unknown = accessKey();
      const imported = accessKey();
      await worker();
      await record(client, a.branch1, summary(known));
      const invoiceId = await importDownloaded(client, a.branch1, invoice(imported));
      await as(a.admin.id);
      await certificate(client, a.branch1);
      const id = await uuid(client);
      await expectCode(client, () => register(client, id, a.branch1, [known], 0), 'FA571');
      await expectCode(client, () => register(client, id, a.branch1, [known], null), 'FA571');
      await expectCode(client, () => register(client, id, a.branch1, [known], 10_000), 'FA571');
      await expectCode(client, () => register(client, id, a.branch1, [], 2), 'FA005');
      await expectCode(client, () => register(client, id, a.branch1, [known, 'abc'], 2), 'FA646');
      await as(a.oneBranchUser.id);
      await expectCode(client, () => register(client, id, a.branch1, [known], 2), 'FA002');
      await as(a.admin.id);
      // A mesma chave lida duas vezes conta uma vez.
      const done = await register(client, id, a.branch1, [known, unknown, imported, unknown], 7);
      expect(done).toMatchObject({ id, branchName: a.branch1.name, volumes: 7, invoices: 3, searching: 2 });
      const { rows: receipt } = await client.query('SELECT * FROM goods_receipt WHERE id = $1', [id]);
      expect(receipt[0]).toMatchObject({ branch_id: a.branch1.id, received_by: a.admin.id, volumes: 7, economic_group_id: a.group.id });
      const { rows: items } = await client.query('SELECT access_key, known FROM goods_receipt_invoice WHERE receipt_id = $1 ORDER BY created_at, id', [id]);
      expect(items).toEqual([{ access_key: known, known: true }, { access_key: unknown, known: false }, { access_key: imported, known: true }]);
      // A busca pela chave começa para as que não têm o XML (a importada não precisa).
      const { rows: searches } = await client.query(
        `SELECT access_key FROM purchase_key_request WHERE branch_id = $1 AND status = 'pending' AND requested_by = $2 AND access_key = ANY ($3)`,
        [a.branch1.id, a.admin.id, [known, unknown, imported]],
      );
      expect(searches.map((row) => row.access_key).sort()).toEqual([known, unknown].sort());
      // O mesmo envio repetido devolve o mesmo registro, sem gravar de novo.
      expect(await register(client, id, a.branch1, [known, unknown, imported], 7)).toMatchObject({ id, volumes: 7, invoices: 3 });
      expect((await client.query('SELECT count(*)::int AS n FROM goods_receipt_invoice WHERE receipt_id = $1', [id])).rows[0].n).toBe(3);
      // Nota já recebida: nem na conferência nem em outro recebimento, de qualquer filial.
      await expectCode(client, () => check(client, a.branch1, known), 'FA568');
      await expectCode(client, async () => register(client, await uuid(client), a.branch1, [unknown], 1), 'FA568');
      await expectCode(client, async () => register(client, await uuid(client), a.branch2, [unknown], 1), 'FA568');
      // O app mostra as filiais em que a pessoa recebe e os recebimentos dela.
      const home = (await client.query('SELECT app.goods_receipt_home() AS r')).rows[0].r;
      expect(home.branches.map((branch) => branch.id)).toContain(a.branch1.id);
      expect(home.recent[0]).toMatchObject({ id, branchName: a.branch1.name, volumes: 7, receivedByName: a.admin.name });
      expect(home.recent[0].invoices.map((row) => [row.accessKey, row.invoiceId, row.supplierName])).toEqual([
        [known, null, 'DISTRIBUIDORA DO RESUMO LTDA'], [unknown, null, null], [imported, invoiceId, 'DISTRIBUIDORA DA CHAVE LTDA'],
      ]);
      // Na retaguarda: o recebimento aparece na lista e na nota do painel da entrada.
      const list = (await client.query('SELECT app.goods_receipts($1) AS r', [a.branch1.id])).rows[0].r;
      expect(list.map((row) => row.id)).toContain(id);
      expect((await client.query('SELECT app.goods_receipts($1) AS r', [a.branch2.id])).rows[0].r.map((row) => row.id)).not.toContain(id);
      const panel = (await client.query('SELECT app.purchase_entry_panel($1) AS p', [a.branch1.id])).rows[0].p;
      expect(panel.rows.find((row) => row.id === invoiceId).receipt).toMatchObject({
        received_by_name: a.admin.name, volumes: 7, branch_name: a.branch1.name,
      });
      // Quem não vê as compras nem recebe não vê os recebimentos; a outra rede também não.
      await as(a.oneBranchUser.id);
      expect((await client.query('SELECT app.goods_receipts(NULL) AS r')).rows[0].r).toEqual([]);
      expect((await client.query('SELECT app.goods_receipt_home() AS r')).rows[0].r).toEqual({ branches: [], recent: [] });
      await as(b.admin.id);
      expect((await client.query('SELECT app.goods_receipts(NULL) AS r')).rows[0].r).toEqual([]);
      expect((await client.query('SELECT count(*)::int AS n FROM v_goods_receipt')).rows[0].n).toBe(0);
    });
  });

  it('sem certificado na filial o recebimento é gravado e a busca não começa; o registro não muda', async () => {
    await session(async (client) => {
      const key = accessKey();
      const id = await uuid(client);
      expect(await register(client, id, a.branch2, [key], 1)).toMatchObject({ invoices: 1, searching: 0 });
      expect((await client.query('SELECT count(*)::int AS n FROM purchase_key_request WHERE access_key = $1', [key])).rows[0].n).toBe(0);
      await client.query('SAVEPOINT s');
      await expect(client.query('UPDATE goods_receipt SET volumes = 9 WHERE id = $1', [id])).rejects.toThrow();
      await client.query('ROLLBACK TO s');
    });
  });

  it('mostra os volumes do frete da nota na leitura da chave, no recebimento e no painel da entrada', async () => {
    await session(async (client, { as, worker }) => {
      const content = (client2, id, value) => client2.query('SELECT app.store_purchase_content($1, $2::jsonb, $3::jsonb)', [id, JSON.stringify(value), '[]']);
      const contentWorker = () => client.query(`SELECT set_config('app.user_id', '', true), set_config('app.worker', 'purchase_content', true)`);
      const several = accessKey();
      const single = accessKey();
      const silent = accessKey();
      const noXml = accessKey();
      await worker();
      const severalId = await importDownloaded(client, a.branch1, invoice(several));
      const singleId = await importDownloaded(client, a.branch1, invoice(single));
      const silentId = await importDownloaded(client, a.branch1, invoice(silent));
      await record(client, a.branch1, summary(noXml));
      await contentWorker();
      // Vários grupos de volumes somam; um só vem como objeto; frete sem volumes (ou zero) não informa.
      await content(client, severalId, { transp: { modFrete: '0', vol: [{ qVol: '3', esp: 'CAIXA' }, { qVol: '2' }, { esp: 'FARDO' }] } });
      await content(client, singleId, { transp: { modFrete: '0', vol: { qVol: '4', esp: 'VOLUME' } } });
      await content(client, silentId, { transp: { modFrete: '9', vol: { qVol: '0' } } });
      await as(a.admin.id);
      expect(await check(client, a.branch1, several)).toMatchObject({ hasXml: true, volumes: 5 });
      expect(await check(client, a.branch1, single)).toMatchObject({ hasXml: true, volumes: 4 });
      expect(await check(client, a.branch1, silent)).toMatchObject({ hasXml: true, volumes: null });
      expect(await check(client, a.branch1, noXml)).toMatchObject({ known: true, hasXml: false, volumes: null });

      const id = await uuid(client);
      await register(client, id, a.branch1, [several, single, silent, noXml], 8);
      const receipts = (await client.query('SELECT app.goods_receipts($1) AS r', [a.branch1.id])).rows[0].r;
      const receipt = receipts.find((row) => row.id === id);
      expect(receipt).toMatchObject({ volumes: 8, invoiceVolumes: { expected: 9, unknown: 2 } });
      expect(receipt.invoices.map((row) => row.volumes)).toEqual([5, 4, null, null]);
      const panel = (await client.query('SELECT app.purchase_entry_panel($1) AS p', [a.branch1.id])).rows[0].p;
      expect(panel.rows.find((row) => row.id === severalId)).toMatchObject({
        volumes: 5, receipt: { volumes: 8, invoice_volumes: { expected: 9, unknown: 2 } },
      });
      expect(panel.rows.find((row) => row.id === silentId).volumes).toBeNull();
    });
  });
});
