import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Tributação pelo NCM (08/12): a central baixa a tabela de NCM (regra por estado) e a de NBS do
// Catálogo e relaciona com o NCM (ou a NBS) do cadastro; a origem é do produto.

let a;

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

const applyNcm = async (items) => (await asWorker('SELECT app.fiscal_ncm_apply($1::jsonb) AS n', [JSON.stringify(items)]))[0].n;
const applyNbs = async (items) => (await asWorker('SELECT app.fiscal_nbs_apply($1::jsonb) AS n', [JSON.stringify(items)]))[0].n;
const entry = async (productId, branch = a.branch1) =>
  (await ownerPool.query('SELECT app.product_tax_entry($1, $2) AS e', [productId, branch.id])).rows[0].e;
const productData = async (productId, branch = a.branch1) =>
  (await ownerPool.query('SELECT data FROM app.pdv_product_data($1, $2)', [branch.id, [productId]])).rows[0].data;
const ruleRow = async (code, state) => (await ownerPool.query(
  `SELECT r.* FROM fiscal_ncm_rule r JOIN fiscal_ncm n ON n.id = r.ncm_id
    WHERE n.code = $1 AND r.state = $2 AND r.deleted_at IS NULL AND n.deleted_at IS NULL`, [code, state],
)).rows[0];

const ncmCode = () => `9${String(randomInt(1e7)).padStart(7, '0')}`;
const externalId = () => String(randomInt(1, 999_999_999));
function gtin() {
  let base = '789';
  for (let i = 0; i < 9; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

/** Item do Catálogo com NCM e origem, e um produto do grupo A vinculado a ele. */
async function linkedProduct({ ncm, origin = '0', nbs = null, taxType = null } = {}) {
  const id = externalId();
  await asWorker('SELECT app.catalog_sync_apply($1::jsonb)', [JSON.stringify([{
    sourceKey: `catalogo:${id}`, name: `Item NCM ${id}`, barcodes: [gtin()], hash: 'a'.repeat(64), origin, ncm,
    ...(nbs ? { details: { nbs }, taxType } : {}),
  }])]);
  const catalogId = (await ownerPool.query('SELECT id FROM catalog_product WHERE source_key = $1 AND deleted_at IS NULL', [`catalogo:${id}`])).rows[0].id;
  const productId = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: `Produto NCM ${id}`, barcode: gtin(), catalogProductId: catalogId }),
  ]))[0].id;
  return { catalogId, productId };
}

const RULE = {
  cest: '1300100', cfop: '5405', cst_icms: '60', icms_rate: '', icms_reduction: '', fcp_rate: '', mva: '', icms_st_rate: '',
  cst_ipi: '', ipi_rate: '', cst_pis: '04', pis_rate: '0', cst_cofins: '04', cofins_rate: '0',
  cst_ibs_cbs: '000', c_class_trib: '000001', ibs_uf_rate: '0,1', ibs_uf_reduction: '', ibs_mun_rate: '', ibs_mun_reduction: '',
  cbs_rate: '0.9', cbs_reduction: '', cst_is: '', c_class_trib_is: '', is_rate: '', is_specific: '', notes: '',
  updated_at: '2026-12-08T10:00:00.000Z',
};

beforeAll(async () => {
  ({ a } = await createFixtures());
  await ownerPool.query("UPDATE branch SET state = 'SP' WHERE id = ANY ($1)", [[a.branch1.id, a.branch2.id]]);
  await ownerPool.query("UPDATE branch SET state = 'RJ' WHERE id = $1", [a.branchFree.id]);
  await ownerPool.query('UPDATE company SET tax_regime = 1 WHERE id = $1', [a.company.id]);
});
afterAll(closePools);

describe('tabela de NCM baixada do Catálogo', () => {
  it('grava a regra de cada estado com o CST e o CSOSN (convertido), e as reduções separadas', async () => {
    const code = ncmCode();
    expect(await applyNcm([{ code, description: 'Medicamentos', states: { SP: RULE, RJ: { ...RULE, cst_icms: '102', cfop: '5102' } } }])).toBe(2);
    expect(await ruleRow(code, 'SP')).toMatchObject({
      status: 'ok', cest: '1300100', cfop: '5405', icms_cst: '60', icms_csosn: '500', pis_cst: '04', ibs_cbs_cst: '000',
      class_trib: '000001', ibs_state_rate: '0.1000', cbs_rate: '0.9000', ibs_city_rate: '0.0000',
    });
    expect(await ruleRow(code, 'RJ')).toMatchObject({ status: 'ok', icms_cst: '00', icms_csosn: '102', cfop: '5102' });
  });

  it('a mesma tabela de novo não grava nada; estado que saiu tem a regra excluída', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'X', states: { SP: RULE, RJ: RULE } }]);
    const before = await ruleRow(code, 'SP');
    expect(await applyNcm([{ code, description: 'X', states: { SP: { ...RULE, updated_at: '2026-12-09T00:00:00Z' }, RJ: RULE } }])).toBe(0);
    expect((await ruleRow(code, 'SP')).version).toBe(before.version);
    expect(await applyNcm([{ code, description: 'X', states: { SP: RULE } }])).toBe(1);
    expect(await ruleRow(code, 'RJ')).toBeUndefined();
  });

  it('regra sem CFOP de venda, com código de ICMS fora da tabela ou sem PIS/COFINS fica incompleta, com o motivo', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'X', states: {
      SP: { ...RULE, cfop: '6108' }, RJ: { ...RULE, cst_icms: '61' }, PR: { ...RULE, cst_pis: '' }, SC: { ...RULE, icms_rate: '180' },
    } }]);
    expect(await ruleRow(code, 'SP')).toMatchObject({ status: 'incomplete', message: 'Sem CFOP de venda dentro do estado (veio 6108).' });
    expect(await ruleRow(code, 'RJ')).toMatchObject({ status: 'incomplete', message: 'Código de ICMS fora da tabela (veio 61).' });
    expect(await ruleRow(code, 'PR')).toMatchObject({ status: 'incomplete', message: 'Sem o CST do PIS e da COFINS.' });
    expect(await ruleRow(code, 'SC')).toMatchObject({ status: 'incomplete', message: 'Valores inválidos: alíquota de ICMS.' });
  });

  it('só a rotina do Catálogo grava a tabela', async () => {
    await expect(asUser(a.admin, 'SELECT app.fiscal_ncm_apply($1::jsonb)', ['[]'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, "SELECT app.fiscal_download_start('ncm', 'manual')")).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('tributação do produto pelo NCM', () => {
  it('o caixa recebe a regra do NCM no estado da filial, com o código do regime, a origem e o CEST da regra', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }]);
    const { productId } = await linkedProduct({ ncm: code, origin: '2' });
    const data = await productData(productId);
    expect(data).toMatchObject({ ncm: code, cest: '1300100' });
    expect(data.taxes).toHaveLength(1);
    expect(data.taxes[0]).toMatchObject({
      valid_from: '2000-01-01', cfop: '5405', origin: 2, icms_cst: null, icms_csosn: '500', pis_cst: '04', cofins_cst: '04',
      ibs_cbs_cst: '000', class_trib: '000001', st_base_mode: null,
    });
    expect(data.taxes[0]).not.toHaveProperty('state');
    // Lucro presumido: CST.
    await ownerPool.query('UPDATE company SET tax_regime = 3 WHERE id = $1', [a.company.id]);
    expect((await productData(productId)).taxes[0]).toMatchObject({ icms_cst: '60', icms_csosn: null });
    await ownerPool.query('UPDATE company SET tax_regime = 1 WHERE id = $1', [a.company.id]);
  });

  it('a origem digitada no cadastro vale por cima da do Catálogo', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }]);
    const { productId } = await linkedProduct({ ncm: code, origin: '0' });
    await ownerPool.query('UPDATE product SET tax_origin = 1 WHERE id = $1', [productId]);
    expect((await entry(productId)).entry.origin).toBe(1);
  });

  it('sem origem, sem NCM, NCM fora da tabela, sem regra no estado e regra incompleta: sem tributação, com o motivo', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'X', states: { SP: RULE, RJ: { ...RULE, cfop: '' } } }]);
    const noOrigin = await linkedProduct({ ncm: code, origin: '' });
    expect(await entry(noOrigin.productId)).toMatchObject({ source: null, reason: 'no_origin' });
    const noNcm = await linkedProduct({ ncm: null });
    expect(await entry(noNcm.productId)).toMatchObject({ source: null, reason: 'no_ncm', message: 'O produto não tem NCM.' });
    const unknown = ncmCode();
    const outside = await linkedProduct({ ncm: unknown });
    expect(await entry(outside.productId)).toMatchObject({ reason: 'ncm_unknown', message: `O NCM ${unknown} não está na tabela do Catálogo.` });
    const linked = await linkedProduct({ ncm: code });
    await ownerPool.query("UPDATE branch SET state = 'MG' WHERE id = $1", [a.branchFree.id]);
    expect(await entry(linked.productId, a.branchFree)).toMatchObject({ reason: 'no_rule', message: `O Catálogo não tem regra do NCM ${code} em MG.` });
    await ownerPool.query("UPDATE branch SET state = 'RJ' WHERE id = $1", [a.branchFree.id]);
    expect(await entry(linked.productId, a.branchFree)).toMatchObject({ reason: 'incomplete' });
    expect((await productData(noNcm.productId)).taxes).toEqual([]);
  });

  it('sem a regra do NCM vale a tributação própria das notas; com a regra, vale a do NCM', async () => {
    const code = ncmCode();
    const { productId } = await linkedProduct({ ncm: code });
    await ownerPool.query(
      `INSERT INTO product_tax_rule (economic_group_id, product_id, tax_regime, state, cfop, origin, icms_csosn, pis_cst, cofins_cst, source_emitted_at)
       VALUES ($1, $2, 1, 'SP', '5102', 0, '102', '49', '49', '2026-06-10T10:00:00-03:00')`, [a.group.id, productId],
    );
    expect(await entry(productId)).toMatchObject({ source: 'own', reason: 'ncm_unknown', entry: { cfop: '5102', own: true } });
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }]);
    expect(await entry(productId)).toMatchObject({ source: 'ncm', reason: null, entry: { cfop: '5405' } });
  });

  it('cópia bloqueada do Catálogo continua com a tributação que tinha guardada', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }]);
    const key = `copy:${externalId()}`;
    const catalogId = (await ownerPool.query('SELECT app.upsert_catalog_product($1::jsonb) AS id', [JSON.stringify({
      sourceKey: key, name: `Cópia ${key}`, ncm: code,
      taxes: [{ regimes: [1], states: ['SP'], validFrom: '2026-01-01', cfop: '5102', origin: 0, icmsCsosn: '102', pisCst: '49', cofinsCst: '49' }],
    })])).rows[0].id;
    const productId = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [
      JSON.stringify({ displayName: `Produto ${key}`, barcode: gtin() }),
    ]))[0].id;
    await ownerPool.query('UPDATE product SET catalog_product_id = $1 WHERE id = $2', [catalogId, productId]);
    expect(await entry(productId)).toMatchObject({ source: 'copy', entry: { cfop: '5102', icms_csosn: '102', valid_from: '2026-01-01' } });
  });

  it('o painel do produto e a cobertura em Fiscal mostram o motivo', async () => {
    const code = ncmCode();
    const { productId } = await linkedProduct({ ncm: code });
    const panel = async () => (await asUser(a.admin, 'SELECT * FROM app.resolve_product_tax($1, $2)', [productId, a.branch1.id]))[0];
    expect(await panel()).toMatchObject({ status: 'no_rule', reason: 'ncm_unknown', source: null, ncm: code });
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }]);
    expect(await panel()).toMatchObject({ status: 'ok', source: 'ncm', cfop: '5405', icms_csosn: '500', cest: '1300100' });
    const problems = await asUser(a.admin, 'SELECT * FROM app.catalog_tax_problems($1)', [a.branch1.id]);
    expect(problems.find((p) => p.product_id === productId)).toBeUndefined();
    const noNcm = await linkedProduct({ ncm: null });
    const again = await asUser(a.admin, 'SELECT * FROM app.catalog_tax_problems($1)', [a.branch1.id]);
    expect(again.find((p) => p.product_id === noNcm.productId)).toMatchObject({ status: 'no_rule', reason: 'no_ncm' });
  });
});

describe('caixas recebem de novo os produtos do NCM que mudou', () => {
  const xids = async (productId) => Object.fromEntries((await ownerPool.query(
    "SELECT branch_id, xid::text AS x FROM sync_change WHERE entity = 'product' AND entity_id = $1 AND deleted_at IS NULL AND branch_id IS NOT NULL",
    [productId],
  )).rows.map((r) => [r.branch_id, r.x]));
  /** Filiais em que o produto foi marcado de novo pela mudança. */
  const marked = async (productId, change) => {
    const before = await xids(productId);
    await change();
    const after = await xids(productId);
    return Object.keys(after).filter((branch) => after[branch] !== before[branch]).sort();
  };

  it('só nas filiais do estado da regra que mudou', async () => {
    const code = ncmCode();
    const { productId } = await linkedProduct({ ncm: code });
    expect(await marked(productId, () => applyNcm([{ code, description: 'X', states: { RJ: RULE } }]))).toEqual([a.branchFree.id]);
    expect(await marked(productId, () => applyNcm([{ code, description: 'X', states: { RJ: RULE, SP: RULE } }])))
      .toEqual([a.branch1.id, a.branch2.id].sort());
    expect(await marked(productId, () => applyNcm([{ code, description: 'X', states: { RJ: RULE, SP: RULE } }]))).toEqual([]);
  });

  it('NCM que saiu da tabela fica inativo e os produtos dele perdem a tributação', async () => {
    const code = ncmCode();
    const other = ncmCode();
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }, { code: other, description: 'Y', states: { SP: RULE } }]);
    const { productId } = await linkedProduct({ ncm: code });
    expect((await entry(productId)).source).toBe('ncm');
    expect(await asWorker("SELECT app.fiscal_download_start('ncm', 'manual') AS ok")).toEqual([{ ok: true }]);
    await asWorker("SELECT app.fiscal_download_finish('ncm', 'ok', 1, 0, NULL, $1)", [[other]]);
    expect(await entry(productId)).toMatchObject({ source: null, reason: 'ncm_unknown' });
    const download = (await ownerPool.query("SELECT * FROM fiscal_table_download WHERE kind = 'ncm' AND deleted_at IS NULL")).rows[0];
    expect(download).toMatchObject({ status: 'ok', total: 1 });
    expect(download.changed).toBeGreaterThanOrEqual(1);
    // A rotina diária só baixa de novo 20 horas depois; o botão baixa na hora.
    expect(await asWorker("SELECT app.fiscal_download_start('ncm', 'schedule') AS ok")).toEqual([{ ok: false }]);
    expect(await asWorker("SELECT app.fiscal_download_start('ncm', 'manual') AS ok")).toEqual([{ ok: true }]);
    expect(await asWorker("SELECT app.fiscal_download_start('ncm', 'manual') AS ok")).toEqual([{ ok: false }]);
    await asWorker("SELECT app.fiscal_download_finish('ncm', 'failed', 0, 0, 'Sem resposta', NULL)");
    // O NCM volta quando aparece de novo na tabela.
    await applyNcm([{ code, description: 'X', states: { SP: RULE } }]);
    expect((await entry(productId)).source).toBe('ncm');
  });
});

describe('tabela de NBS', () => {
  it('serviço usa a NBS do Catálogo: valor do município da filial, de todos os municípios ou da NBS', async () => {
    const nbs = `1${String(randomInt(1e8)).padStart(8, '0')}`;
    await ownerPool.query("UPDATE branch SET city_code = '3550308' WHERE id = $1", [a.branch1.id]);
    await ownerPool.query("UPDATE branch SET city_code = '3304557' WHERE id = $1", [a.branch2.id]);
    expect(await applyNbs([{
      code: nbs, description: 'Aplicação de injetáveis', item_lc116: '04.03', iss_rate: '5', cst_pis: '01', pis_rate: '0.65',
      cst_cofins: '01', cofins_rate: '3', cst_ibs_cbs: '000', c_class_trib: '000001', ibs_uf_rate: '0.1', cbs_rate: '0.9',
      ibs_mun_rate: '', updated_at: '2026-12-08T10:00:00Z',
      municipalities: [{ ibge: '', iss_rate: '3', ibs_mun_rate: '' }, { ibge: '3550308', iss_rate: '2', ibs_mun_rate: '0.05' }],
    }])).toBe(1);
    const { productId } = await linkedProduct({ ncm: null, nbs, taxType: 'service' });
    const rows = await asUser(a.admin, 'SELECT * FROM app.product_service_tax($1)', [productId]);
    const one = rows.find((r) => r.branch_id === a.branch1.id);
    const two = rows.find((r) => r.branch_id === a.branch2.id);
    expect(one).toMatchObject({ status: 'ok', nbs, lc116_item: '04.03', iss_rate: '2.0000', ibs_city_rate: '0.0500', pis_cst: '01', class_trib: '000001' });
    expect(two).toMatchObject({ status: 'ok', iss_rate: '3.0000', ibs_city_rate: '0' });
    // A mesma tabela de novo não grava nada.
    expect(await applyNbs([{
      code: nbs, description: 'Aplicação de injetáveis', item_lc116: '04.03', iss_rate: '5', cst_pis: '01', pis_rate: '0.65',
      cst_cofins: '01', cofins_rate: '3', cst_ibs_cbs: '000', c_class_trib: '000001', ibs_uf_rate: '0.1', cbs_rate: '0.9',
      ibs_mun_rate: '', updated_at: '2026-12-09T10:00:00Z',
      municipalities: [{ ibge: '', iss_rate: '3', ibs_mun_rate: '' }, { ibge: '3550308', iss_rate: '2', ibs_mun_rate: '0.05' }],
    }])).toBe(0);
  });

  it('serviço sem NBS ou com NBS fora da tabela mostra o motivo', async () => {
    const missing = `2${String(randomInt(1e8)).padStart(8, '0')}`;
    const { productId } = await linkedProduct({ ncm: null, nbs: missing, taxType: 'service' });
    const rows = await asUser(a.admin, 'SELECT * FROM app.product_service_tax($1)', [productId]);
    expect(rows[0]).toMatchObject({ status: 'no_rule', message: `A NBS ${missing} não está na tabela do Catálogo.` });
  });
});
