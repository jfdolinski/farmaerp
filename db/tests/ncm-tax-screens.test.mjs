import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Tributação pelo NCM, parte da retaguarda (08/12): busca e detalhe das tabelas de NCM e NBS, com
// os produtos do grupo de cada código, e a origem, o NCM e a NBS digitados no cadastro.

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

const applyNcm = (items) => asWorker('SELECT app.fiscal_ncm_apply($1::jsonb)', [JSON.stringify(items)]);
const applyNbs = (items) => asWorker('SELECT app.fiscal_nbs_apply($1::jsonb)', [JSON.stringify(items)]);
const entry = async (productId, branch = a.branch1) =>
  (await ownerPool.query('SELECT app.product_tax_entry($1, $2) AS e', [productId, branch.id])).rows[0].e;
const product = async (id) => (await ownerPool.query('SELECT tax_origin, own_ncm, own_nbs FROM product WHERE id = $1', [id])).rows[0];

const ncmCode = () => `8${String(randomInt(1e7)).padStart(7, '0')}`;
const nbsCode = () => `1${String(randomInt(1e8)).padStart(8, '0')}`;
function gtin() {
  let base = '789';
  for (let i = 0; i < 9; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

/** Produto sem Catálogo, com NCM e NBS próprios. */
async function ownProduct(group, { ncm = null, nbs = null } = {}) {
  const id = (await asUser(group.admin, 'SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: `Produto telas ${randomInt(1e9)}`, barcode: gtin() }),
  ]))[0].id;
  await ownerPool.query('UPDATE product SET own_ncm = $2, own_nbs = $3 WHERE id = $1', [id, ncm, nbs]);
  return id;
}

const RULE = {
  cest: '1300100', cfop: '5405', cst_icms: '60', icms_rate: '', icms_reduction: '', fcp_rate: '', mva: '', icms_st_rate: '',
  cst_ipi: '99', ipi_rate: '0', cst_pis: '04', pis_rate: '0', cst_cofins: '04', cofins_rate: '0',
  cst_ibs_cbs: '000', c_class_trib: '000001', ibs_uf_rate: '0,1', ibs_uf_reduction: '', ibs_mun_rate: '', ibs_mun_reduction: '',
  cbs_rate: '0.9', cbs_reduction: '', cst_is: '', c_class_trib_is: '', is_rate: '', is_specific: '', notes: 'Conferir',
  updated_at: '2026-12-08T10:00:00.000Z',
};

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  await ownerPool.query("UPDATE branch SET state = 'SP' WHERE id = ANY ($1)", [[a.branch1.id, a.branch2.id]]);
  await ownerPool.query('UPDATE company SET tax_regime = 1 WHERE id = $1', [a.company.id]);
});
afterAll(closePools);

describe('tela NCM e NBS', () => {
  it('busca o NCM pelo código (com ou sem pontos) e pela descrição, com regras e produtos do grupo', async () => {
    const code = ncmCode();
    const word = `Telas${randomInt(1e9)}`;
    await applyNcm([{ code, description: `Produto ${word}`, states: { SP: RULE, RJ: { ...RULE, cfop: '' } } }]);
    await ownProduct(a, { ncm: code });
    await ownProduct(b, { ncm: code });

    const dotted = `${code.slice(0, 4)}.${code.slice(4, 6)}.${code.slice(6)}`;
    for (const query of [code, dotted, word.toLowerCase()]) {
      const rows = await asUser(a.admin, 'SELECT * FROM app.fiscal_ncm_search($1)', [query]);
      expect(rows.find((row) => row.code === code)).toMatchObject({ states: '1', incomplete: '1', products: '1', active: true });
    }
    // "Usados": só os NCMs de produtos do grupo.
    const used = await asUser(a.admin, 'SELECT code FROM app.fiscal_ncm_search($1, true, 500)', [code.slice(0, 3)]);
    expect(used.map((row) => row.code)).toContain(code);
    const otherCode = ncmCode();
    await applyNcm([{ code: otherCode, description: `Sem produto ${word}`, states: { SP: RULE } }]);
    expect((await asUser(a.admin, 'SELECT code FROM app.fiscal_ncm_search($1, true)', [otherCode])).length).toBe(0);
    expect((await asUser(a.admin, 'SELECT code FROM app.fiscal_ncm_search($1)', [otherCode])).length).toBe(1);
  });

  it('detalhe do NCM: regra de cada estado (com IPI), estados das filiais e só os produtos do grupo', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'Detalhe', states: { SP: RULE, RJ: { ...RULE, cfop: '' } } }]);
    const mine = await ownProduct(a, { ncm: code });
    await ownProduct(b, { ncm: code });
    const [{ d }] = await asUser(a.admin, 'SELECT app.fiscal_ncm_detail($1) AS d', [code]);
    expect(d).toMatchObject({ code, description: 'Detalhe', active: true, products_total: 1, branch_states: ['SP'] });
    expect(d.rules.map((rule) => [rule.state, rule.status])).toEqual([['RJ', 'incomplete'], ['SP', 'ok']]);
    expect(d.rules[1]).toMatchObject({ cfop: '5405', icms_cst: '60', icms_csosn: '500', ipi_cst: '99', notes: 'Conferir' });
    expect(d.rules[1].source_values).toBeUndefined();
    expect(d.products).toEqual([expect.objectContaining({ id: mine, linked: false })]);

    await expect(asUser(a.admin, 'SELECT app.fiscal_ncm_detail($1)', ['00000000'])).rejects.toSatisfy(hasCode('FA006'));
  });

  it('busca e detalhe da NBS com os municípios e os produtos do grupo', async () => {
    const code = nbsCode();
    await applyNbs([{
      code, description: 'Aplicação de injetáveis', item_lc116: '4.03', iss_rate: '2', cst_pis: '01', pis_rate: '0,65',
      municipalities: [{ ibge: '', uf: 'SP', municipality: '', iss_rate: '3' }, { ibge: '3550308', uf: 'SP', municipality: 'São Paulo', iss_rate: '5' }],
      updated_at: '2026-12-08T10:00:00.000Z',
    }]);
    const mine = await ownProduct(a, { nbs: code });
    const [row] = await asUser(a.admin, 'SELECT * FROM app.fiscal_nbs_search($1)', [code]);
    expect(row).toMatchObject({ code, lc116_item: '4.03', iss_rate: '2', municipalities: 2, products: '1' });
    const [{ d }] = await asUser(a.admin, 'SELECT app.fiscal_nbs_detail($1) AS d', [code]);
    expect(d).toMatchObject({ code, products_total: 1, values: { item_lc116: '4.03', cst_pis: '01' } });
    expect(d.municipalities).toHaveLength(2);
    expect(d.products).toEqual([expect.objectContaining({ id: mine })]);
  });

  it('sem fiscal.view nem fiscal.manage não consulta', async () => {
    for (const sql of [
      "SELECT * FROM app.fiscal_ncm_search('')", "SELECT app.fiscal_ncm_detail('00000000')",
      "SELECT * FROM app.fiscal_nbs_search('')", "SELECT app.fiscal_nbs_detail('000000000')",
    ]) {
      await expect(asUser(a.oneBranchUser, sql)).rejects.toSatisfy(hasCode('FA002'));
    }
  });
});

describe('origem, NCM e NBS no cadastro', () => {
  it('grava só o que veio, limpa com vazio, aceita pontos; a origem e o NCM mudam a tributação', async () => {
    const code = ncmCode();
    await applyNcm([{ code, description: 'Cadastro', states: { SP: RULE } }]);
    const id = await ownProduct(a);
    expect((await entry(id)).reason).toBe('no_ncm');

    const dotted = `${code.slice(0, 4)}.${code.slice(4, 6)}.${code.slice(6)}`;
    await asUser(a.admin, 'SELECT app.set_product_tax_info($1, $2::jsonb)', [id, JSON.stringify({ ownNcm: dotted })]);
    expect(await product(id)).toEqual({ tax_origin: null, own_ncm: code, own_nbs: null });
    expect((await entry(id)).reason).toBe('no_origin');

    await asUser(a.admin, 'SELECT app.set_product_tax_info($1, $2::jsonb)', [id, JSON.stringify({ taxOrigin: '2' })]);
    const result = await entry(id);
    expect(result).toMatchObject({ source: 'ncm', ncm: code });
    expect(result.entry.origin).toBe(2);

    await asUser(a.admin, 'SELECT app.set_product_tax_info($1, $2::jsonb)', [id, JSON.stringify({ ownNbs: '1.0101.11.00', taxOrigin: '' })]);
    expect(await product(id)).toEqual({ tax_origin: null, own_ncm: code, own_nbs: '101011100' });
  });

  it('confere os valores e o grupo', async () => {
    const id = await ownProduct(a);
    const set = (user, data) => asUser(user, 'SELECT app.set_product_tax_info($1, $2::jsonb)', [id, JSON.stringify(data)]);
    await expect(set(a.admin, { taxOrigin: 9 })).rejects.toSatisfy(hasCode('FA294'));
    await expect(set(a.admin, { ownNbs: '123' })).rejects.toSatisfy(hasCode('FA294'));
    await expect(set(a.admin, { ownNcm: '1234' })).rejects.toSatisfy(hasCode('FA295'));
    await expect(set(b.admin, { taxOrigin: 1 })).rejects.toSatisfy(hasCode('FA006'));
    await expect(set(a.oneBranchUser, { taxOrigin: 1 })).rejects.toSatisfy(hasCode('FA002'));
  });
});
