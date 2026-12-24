import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Exportação de XML: a filial 1 do grupo A tem documentos de várias origens em novembro de 2026 e
// alguns fora do período; a filial 2 está em produção (não exporta o que é de homologação).

let a;
let b;
let importId;
let exporter;
const FROM = '2026-11-01';
const TO = '2026-11-30';
const pad = (text) => `${text}${' '.repeat(Math.max(0, 120 - text.length))}`;
const xmlOf = (tag, extra = '') => pad(`<?xml version="1.0"?><${tag}>${extra}</${tag}>`);

function accessKey(number) {
  const base = `3526111234567800019955001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
async function committed(setup, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), async (c) => (await c.query(sql, params)).rows[0].x);
const asWorker = (sql, params = []) =>
  committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'xml_export', true)"), async (c) => (await c.query(sql, params)).rows[0].x);
const request = (user, company, branch, from = FROM, to = TO, kinds = ['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported']) =>
  asUser(user, 'SELECT app.xml_export_request($1, $2, $3, $4, $5) AS x', [company, branch, from, to, kinds]);
/** Todas as linhas de uma origem, página a página. */
async function pages(id, source, limit = 2) {
  const rows = [];
  let after = null;
  for (;;) {
    const page = await asWorker('SELECT app.xml_export_page($1, $2, $3, $4) AS x', [id, source, after, limit]);
    rows.push(...page);
    if (page.length < limit) return rows;
    after = page.at(-1).id;
  }
}
/** Só as exportações deste teste: a fila é da plataforma inteira. */
async function claimMine(id) {
  for (let i = 0; i < 50; i += 1) {
    const job = await asWorker('SELECT app.xml_export_claim() AS x');
    if (!job) return null;
    if (job.id === id) return job;
  }
  return null;
}

const keys = {};
beforeAll(async () => {
  ({ a, b } = await createFixtures());
  importId = (await ownerPool.query(
    "INSERT INTO document_import (economic_group_id, file_name, size_bytes, created_by) VALUES ($1, 'NOTAS.ZIP', 1000, $2) RETURNING id", [a.group.id, a.admin.id])).rows[0].id;
  const sale = (branch, at, { model = '65', canceled = false, number = randomInt(1, 999_999_999) } = {}) => {
    const key = accessKey(number);
    return ownerPool.query(
      `INSERT INTO imported_sale (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, subtotal, discount_total, total, change_amount, xml, canceled_at)
       VALUES ($1, $2, $3, $4, $5, 1, $6, $7, 50, 0, 50, 0, $8, CASE WHEN $9 THEN $7::timestamptz END)`,
      [a.group.id, branch.id, importId, key, model, number, at, xmlOf('nfeProc', key), canceled]).then(() => key);
  };
  // Vendas importadas: três no período (uma cancelada, uma NF-e), uma na véspera e uma no dia seguinte.
  keys.sale1 = await sale(a.branch1, '2026-11-01T00:10:00-03:00', { number: 11 });
  keys.sale2 = await sale(a.branch1, '2026-11-15T12:00:00-03:00', { canceled: true });
  keys.sale3 = await sale(a.branch1, '2026-11-30T23:50:00-03:00', { model: '55' });
  await sale(a.branch1, '2026-10-31T23:50:00-03:00');
  await sale(a.branch1, '2026-12-01T00:10:00-03:00');
  keys.saleBranch2 = await sale(a.branch2, '2026-11-10T12:00:00-03:00');

  keys.note = accessKey(501);
  await ownerPool.query(
    `INSERT INTO imported_stock_note (economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, kind, own_issued, cfop, total, xml)
     VALUES ($1, $2, $3, $4, '55', 1, 501, '2026-11-05T10:00:00-03:00', 'purchase', false, '1102', 300, $5)`,
    [a.group.id, a.branch1.id, importId, keys.note, xmlOf('nfeProc', keys.note)]);

  // Baixados da Sefaz: nota completa e evento entram pela data do XML; o resumo e a nota de outubro não.
  const dfe = (nsu, schema, key, xml, kind = 'nfe') => ownerPool.query(
    'INSERT INTO dfe_document (economic_group_id, branch_id, nsu, schema, access_key, xml, kind) VALUES ($1, $2, $3, $4, $5, $6, $7)',
    [a.group.id, a.branch1.id, String(nsu).padStart(15, '0'), schema, key, xml, kind]);
  keys.dfeNote = accessKey(601);
  keys.dfeOld = accessKey(602);
  await dfe(1, 'procNFe_v4.00', keys.dfeNote, xmlOf('nfeProc', '<dhEmi>2026-11-20T09:00:00-03:00</dhEmi>'));
  await dfe(2, 'resNFe_v1.01', accessKey(603), xmlOf('resNFe', '<dhEmi>2026-11-20T09:00:00-03:00</dhEmi>'));
  await dfe(3, 'procEventoNFe_v1.00', keys.dfeNote, xmlOf('procEventoNFe', '<dhEvento>2026-11-21T09:00:00-03:00</dhEvento>'));
  await dfe(4, 'procNFe_v4.00', keys.dfeOld, xmlOf('nfeProc', '<dhEmi>2026-10-20T09:00:00-03:00</dhEmi>'));
  await dfe(5, 'NFSE', null, xmlOf('NFSe', '<dhEmi>2026-11-22T09:00:00-03:00</dhEmi>'), 'nfse');

  keys.correction = accessKey(701);
  await ownerPool.query(
    "INSERT INTO supplier_correction (economic_group_id, branch_id, access_key, sequence, registered_at, xml) VALUES ($1, $2, $3, 2, '2026-11-12T10:00:00-03:00', $4)",
    [a.group.id, a.branch1.id, keys.correction, xmlOf('procEventoNFe')]);

  // Inutilizações: a filial 2 está em produção e não exporta a de homologação.
  await ownerPool.query('UPDATE branch SET nfce_environment = 1 WHERE id = $1', [a.branch2.id]);
  const voided = (branch, environment, first) => ownerPool.query(
    `INSERT INTO fiscal_number_void (economic_group_id, branch_id, model, series, first_number, last_number, environment, reason, protocol, xml, voided_at)
     VALUES ($1, $2, '65', 1, $3::bigint, $3::bigint + 4, $4, 'NUMERAÇÃO PULADA NO TESTE', '135260000000001', $5, '2026-11-08T10:00:00-03:00')`,
    [a.group.id, branch.id, first, environment, xmlOf('procInutNFe')]);
  await voided(a.branch1, 2, 100);
  await voided(a.branch2, 2, 200);
  await voided(a.branch2, 1, 300);

  // Quem exporta só na filial 1.
  const role = (await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, 'EXPORTA XML') RETURNING id", [a.group.id])).rows[0].id;
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'fiscal.xml_export'", [role]);
  exporter = (await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'EXPORTADOR DA FILIAL 1') RETURNING *", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [exporter.id, role]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [exporter.id, a.branch1.id]);
});

afterAll(async () => {
  // Nada deste teste fica na fila da plataforma.
  await ownerPool.query("UPDATE xml_export SET status = 'failed', finished_at = now() WHERE status IN ('queued', 'running') AND economic_group_id = ANY ($1)", [[a.group.id, b.group.id]]);
  await closePools();
});

describe('exportação de XML', () => {
  it('só pede quem tem a permissão na filial, com período e tipos válidos', async () => {
    await expect(request(a.oneBranchUser, a.company.id, null)).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.oneBranchUser, 'SELECT app.xml_export_list() AS x')).rejects.toSatisfy(hasCode('FA002'));
    // Empresa de outro grupo e filial sem a permissão.
    await expect(request(a.admin, b.company.id, null)).rejects.toSatisfy(hasCode('FA002'));
    await expect(request(exporter, a.company.id, a.branch2.id)).rejects.toSatisfy(hasCode('FA002'));
    await expect(request(a.admin, a.company.id, null, TO, FROM)).rejects.toSatisfy(hasCode('FA005'));
    await expect(request(a.admin, a.company.id, null, '2025-01-01', '2026-11-30')).rejects.toSatisfy(hasCode('FA005'));
    await expect(request(a.admin, a.company.id, null, '2999-01-01', '2999-01-31')).rejects.toSatisfy(hasCode('FA005'));
    await expect(request(a.admin, a.company.id, null, FROM, TO, [])).rejects.toSatisfy(hasCode('FA005'));
    await expect(request(a.admin, a.company.id, null, FROM, TO, ['tudo'])).rejects.toSatisfy(hasCode('FA005'));

    const list = await asUser(exporter, 'SELECT app.xml_export_list() AS x');
    expect(list.companies).toEqual([{ id: a.company.id, name: a.company.trade_name, cnpj_root: a.company.cnpj_root,
      branches: [{ id: a.branch1.id, name: a.branch1.name, cnpj: a.branch1.cnpj }] }]);
    expect(list.exports).toEqual([]);
  });

  it('monta a exportação da filial: o que entra, o que fica de fora e a paginação', async () => {
    const id = await request(exporter, a.company.id, null);
    // Uma por pessoa de cada vez.
    await expect(request(exporter, a.company.id, a.branch1.id)).rejects.toSatisfy(hasCode('FA420'));
    await expect(asUser(exporter, 'SELECT app.xml_export_claim() AS x')).rejects.toSatisfy(hasCode('FA002'));

    const job = await claimMine(id);
    expect(job).toMatchObject({ id, origin: 'manual', date_from: FROM, date_to: TO, part_bytes: 1500 * 1024 * 1024 });
    expect(job.sources).toEqual(['sale_nfce', 'sale_nfe', 'central_nfe', 'sale_cancel', 'central_cancel', 'correction', 'void',
      'purchase', 'dfe', 'supplier_correction', 'imported_sale', 'imported_note']);

    const cnpj = a.branch1.cnpj;
    const sales = await pages(id, 'imported_sale');
    expect(sales.map((r) => [r.path, r.day, r.model, r.status, r.total])).toEqual([
      [`${cnpj}/Importadas/NFC-e/${keys.sale1}-nfce.xml`, '2026-11-01', '65', 'AUTORIZADA', 50],
      [`${cnpj}/Importadas/NFC-e/${keys.sale2}-nfce.xml`, '2026-11-15', '65', 'CANCELADA', 50],
      [`${cnpj}/Importadas/NF-e/${keys.sale3}-nfe.xml`, '2026-11-30', '55', 'AUTORIZADA', 50],
    ]);
    expect(sales[0]).toMatchObject({ access_key: keys.sale1, number: 11, series: 1, cnpj, folder: 'Importadas/NFC-e' });
    expect(sales[0].xml).toContain(keys.sale1);
    expect((await pages(id, 'imported_note')).map((r) => r.path)).toEqual([`${cnpj}/Importadas/NF-e/${keys.note}-nfe.xml`]);
    expect((await pages(id, 'dfe', 1)).map((r) => [r.path, r.day, r.status])).toEqual([
      [`${cnpj}/Recebidas/Sefaz/NF-e/${keys.dfeNote}-000000000000001-nfe.xml`, '2026-11-20', 'NAO LANCADA'],
      [`${cnpj}/Recebidas/Sefaz/NF-e/${keys.dfeNote}-000000000000003-evento.xml`, '2026-11-21', 'EVENTO'],
      [`${cnpj}/Recebidas/Sefaz/NFS-e/nsu-000000000000005-nfse.xml`, '2026-11-22', 'NFS-E'],
    ]);
    expect((await pages(id, 'supplier_correction')).map((r) => r.path)).toEqual([`${cnpj}/Recebidas/Sefaz/NF-e/${keys.correction}-carta-correcao-02.xml`]);
    expect((await pages(id, 'void')).map((r) => r.path)).toEqual([`${cnpj}/Emitidas/Eventos/inutilizacao-65-1-100-104.xml`]);
    for (const source of ['sale_nfce', 'sale_nfe', 'central_nfe', 'sale_cancel', 'central_cancel', 'correction', 'purchase']) {
      expect(await pages(id, source)).toEqual([]);
    }
    await expect(asWorker('SELECT app.xml_export_page($1, $2, NULL, 10) AS x', [id, 'outra'])).rejects.toSatisfy(hasCode('FA005'));
    await expect(asWorker('SELECT app.xml_export_page($1, $2, NULL, 501) AS x', [id, 'dfe'])).rejects.toSatisfy(hasCode('FA005'));

    // Enquanto roda, não há o que baixar.
    await expect(asUser(exporter, 'SELECT app.xml_export_download($1, 1) AS x', [id])).rejects.toSatisfy(hasCode('FA421'));
    await asWorker('SELECT app.xml_export_finish($1, 9, 12345, 1) AS x', [id]);
    await expect(asWorker('SELECT app.xml_export_finish($1, 9, 12345, 1) AS x', [id])).rejects.toSatisfy(hasCode('FA006'));

    const [item] = (await asUser(exporter, 'SELECT app.xml_export_list() AS x')).exports;
    expect(item).toMatchObject({ id, status: 'done', documents: 9, bytes: 12345, parts: 1, branches: 1, branch_name: a.branch1.name,
      date_from: FROM, date_to: TO, origin: 'manual', user_name: 'EXPORTADOR DA FILIAL 1', mine: true, error_code: null });
    expect(await asUser(exporter, 'SELECT app.xml_export_download($1, 1) AS x', [id])).toEqual({ file_name: `xml-${a.company.cnpj_root}-${FROM}-a-${TO}.zip` });
    await expect(asUser(exporter, 'SELECT app.xml_export_download($1, 2) AS x', [id])).rejects.toSatisfy(hasCode('FA421'));
    await expect(asUser(b.admin, 'SELECT app.xml_export_download($1, 1) AS x', [id])).rejects.toSatisfy(hasCode('FA006'));
    await expect(asUser(a.oneBranchUser, 'SELECT app.xml_export_download($1, 1) AS x', [id])).rejects.toSatisfy(hasCode('FA006'));

    // Sete dias depois o arquivo vence.
    await ownerPool.query("UPDATE xml_export SET finished_at = now() - interval '8 days' WHERE id = $1", [id]);
    expect(await asWorker('SELECT app.xml_export_expire() AS x')).toContain(id);
    await expect(asUser(exporter, 'SELECT app.xml_export_download($1, 1) AS x', [id])).rejects.toSatisfy(hasCode('FA421'));
  });

  it('empresa inteira: uma exportação com todas as filiais; produção não leva documento de homologação', async () => {
    const id = await request(a.admin, a.company.id, null, FROM, TO, ['events', 'imported']);
    // Quem só exporta na filial 1 não vê a exportação da empresa inteira.
    expect((await asUser(exporter, 'SELECT app.xml_export_list() AS x')).exports.map((e) => e.id)).not.toContain(id);
    expect((await asUser(a.admin, 'SELECT app.xml_export_list() AS x')).exports[0]).toMatchObject({ id, status: 'queued', branches: 3, branch_name: null, kinds: ['events', 'imported'] });
    const job = await claimMine(id);
    expect(job.sources).toEqual(['sale_cancel', 'central_cancel', 'correction', 'void', 'imported_sale', 'imported_note']);
    expect((await pages(id, 'void', 50)).map((r) => r.path).sort()).toEqual([
      `${a.branch1.cnpj}/Emitidas/Eventos/inutilizacao-65-1-100-104.xml`,
      `${a.branch2.cnpj}/Emitidas/Eventos/inutilizacao-65-1-300-304.xml`,
    ]);
    expect((await pages(id, 'imported_sale', 50)).map((r) => r.access_key).sort()).toEqual([keys.sale1, keys.sale2, keys.sale3, keys.saleBranch2].sort());
    await expect(asWorker('SELECT app.xml_export_page($1, $2, NULL, 10) AS x', [id, 'dfe'])).rejects.toSatisfy(hasCode('FA005'));

    // A API caiu no meio: depois de 30 minutos a exportação volta para a fila, até 3 vezes.
    await ownerPool.query("UPDATE xml_export SET started_at = now() - interval '31 minutes' WHERE id = $1", [id]);
    expect(await claimMine(id)).toMatchObject({ id });
    await ownerPool.query("UPDATE xml_export SET started_at = now() - interval '31 minutes' WHERE id = $1", [id]);
    expect(await claimMine(id)).toMatchObject({ id });
    await ownerPool.query("UPDATE xml_export SET started_at = now() - interval '31 minutes' WHERE id = $1", [id]);
    expect(await claimMine(id)).toBeNull();
    expect((await asUser(a.admin, 'SELECT app.xml_export_list() AS x')).exports[0]).toMatchObject({ id, status: 'failed', error_code: 'FA422' });
  });

  it('falha registrada pela rotina aparece com o código', async () => {
    const id = await request(a.admin, a.company.id, a.branch1.id, FROM, TO, ['purchases']);
    expect(await claimMine(id)).toMatchObject({ id, sources: ['purchase'] });
    await asWorker('SELECT app.xml_export_fail($1, $2) AS x', [id, 'FA423']);
    expect((await asUser(a.admin, 'SELECT app.xml_export_list() AS x')).exports[0]).toMatchObject({ id, status: 'failed', error_code: 'FA423', parts: 0 });
  });
});
