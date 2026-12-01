import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser, withCheckDigits } from './helpers.mjs';

// Responsável técnico na nota (NT 2018.005): cadastro único da plataforma, CSRT cifrado por UF,
// entrega ao caixa no envelope do certificado e o aviso de mudança aos caixas da UF.

let a;
let platform;
const DAY = 24 * 60 * 60 * 1000;
const key = () => randomBytes(32).toString('base64url');
const CNPJ = withCheckDigits('112223330001');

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
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asTerminal = (terminal, sql, params) => run((c) => setTerminal(c, terminal.id), sql, params);
const setResponsible = (user, cnpj = CNPJ, contact = 'Equipe FarmaERP', email = 'Suporte@Exemplo.com.br', phone = '(41) 3333-4444') =>
  asUser(user, 'SELECT app.set_technical_responsible($1, $2, $3, $4)', [cnpj, contact, email, phone]);
const setCsrt = (user, state, id, token = randomBytes(60)) =>
  asUser(user, 'SELECT app.set_technical_responsible_csrt($1, $2::smallint, $3)', [state, id, token]);
const screen = (user) => asUser(user, 'SELECT app.technical_responsible() AS r').then((r) => r[0].r);
const fiscalData = (branch, terminal) =>
  ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS d', [branch.id, terminal.id]).then((r) => r.rows[0].d);
const changeXid = (branch) =>
  ownerPool.query("SELECT xid::text FROM sync_change WHERE entity = 'fiscal' AND entity_id = $1 AND branch_id = $1 AND deleted_at IS NULL", [branch.id])
    .then((r) => r.rows[0]?.xid ?? null);
const settings = (user, branch) =>
  asUser(user, 'SELECT * FROM app.nfce_settings() WHERE branch_id = $1', [branch.id]).then((r) => r[0]);

beforeAll(async () => {
  ({ a } = await createFixtures());
  platform = a.admin;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
  // Começa sem cadastro (a tabela é única para todos os clientes).
  await ownerPool.query('UPDATE technical_responsible_csrt SET deleted_at = now() WHERE deleted_at IS NULL');
  await ownerPool.query('UPDATE technical_responsible SET deleted_at = now() WHERE deleted_at IS NULL');
  // Filial 1 emite NFC-e em SP; a filial 2 fica em SC.
  await ownerPool.query("UPDATE branch SET state = 'SP' WHERE id = $1", [a.branch1.id]);
  await ownerPool.query("UPDATE branch SET state = 'SC' WHERE id = $1", [a.branch2.id]);
  await asUser(a.admin, 'SELECT app.set_branch_csc($1, $2, $3)', [a.branch1.id, '000001', randomBytes(48)]);
  await asUser(a.admin, 'SELECT app.set_branch_certificate($1, $2::jsonb, $3, $4)', [
    a.branch1.id,
    JSON.stringify({
      subjectName: `EMPRESA ${a.root}:${a.branch1.cnpj}`, cnpj: a.branch1.cnpj,
      validFrom: new Date(Date.now() - DAY).toISOString(), validTo: new Date(Date.now() + 200 * DAY).toISOString(),
      fingerprint: createHash('sha256').update(randomBytes(16)).digest('hex'),
    }),
    randomBytes(64), randomBytes(32),
  ]);
  await asUser(a.admin, 'SELECT app.set_company_tax_regime($1, $2::smallint)', [a.company.id, 1]);
  await asUser(a.admin, 'SELECT app.set_branch_state_registration($1, $2)', [a.branch1.id, '110042490114']);
  await asUser(a.admin, 'SELECT app.set_branch_nfce($1, true, 2::smallint, 24::smallint)', [a.branch1.id]);
  await asTerminal(a.terminal1, 'SELECT app.set_terminal_fiscal_key($1)', [key()]);
});
afterAll(async () => {
  // A tabela é de todos os clientes: os outros testes continuam sem responsável técnico.
  await ownerPool.query('UPDATE technical_responsible_csrt SET deleted_at = now() WHERE deleted_at IS NULL');
  await ownerPool.query('UPDATE technical_responsible SET deleted_at = now() WHERE deleted_at IS NULL');
  await ownerPool.query('UPDATE platform_admin SET deleted_at = now() WHERE user_id = $1 AND deleted_at IS NULL', [platform.id]);
  await closePools();
});

describe('cadastro do responsável técnico', () => {
  it('só o administrador da plataforma; confere CNPJ, contato, e-mail e telefone', async () => {
    await expect(setResponsible(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(screen(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setCsrt(platform, 'SP', 1)).rejects.toSatisfy(hasCode('FA707'));
    expect(await screen(platform)).toMatchObject({ responsible: null, csrt: [] });

    await expect(setResponsible(platform, '11222333000100')).rejects.toSatisfy(hasCode('FA211'));
    await expect(setResponsible(platform, CNPJ, 'E')).rejects.toSatisfy(hasCode('FA705'));
    await expect(setResponsible(platform, CNPJ, 'E'.repeat(61))).rejects.toSatisfy(hasCode('FA705'));
    await expect(setResponsible(platform, CNPJ, 'Equipe', 'sem-arroba')).rejects.toSatisfy(hasCode('FA705'));
    await expect(setResponsible(platform, CNPJ, 'Equipe', `${'a'.repeat(55)}@b.com`)).rejects.toSatisfy(hasCode('FA705'));
    await expect(setResponsible(platform, CNPJ, 'Equipe', 'a@b.com.br', '12345')).rejects.toSatisfy(hasCode('FA705'));
    await expect(setResponsible(platform, CNPJ, 'Equipe', 'a@b.com.br', '1'.repeat(15))).rejects.toSatisfy(hasCode('FA705'));

    const before = await changeXid(a.branch2);
    await setResponsible(platform);
    expect(await changeXid(a.branch2)).not.toBe(before);
    const expected = { cnpj: CNPJ, contact: 'Equipe FarmaERP', email: 'suporte@exemplo.com.br', phone: '4133334444' };
    expect((await screen(platform)).responsible).toEqual(expected);
    expect((await fiscalData(a.branch1, a.terminal1)).nfce.technical_responsible).toEqual(expected);
    expect((await screen(platform)).nfce_states).toContain('SP');

    // Salvar de novo o mesmo não gera mudança; outro contato atualiza a linha única.
    const same = await changeXid(a.branch2);
    await setResponsible(platform);
    expect(await changeXid(a.branch2)).toBe(same);
    await setResponsible(platform, CNPJ, 'Outro Contato');
    expect((await fiscalData(a.branch2, a.terminal2)).nfce.technical_responsible.contact).toBe('Outro Contato');
    const { rows } = await ownerPool.query('SELECT count(*)::int AS n FROM technical_responsible WHERE deleted_at IS NULL');
    expect(rows[0].n).toBe(1);
    await expect(ownerPool.query('INSERT INTO technical_responsible (cnpj, contact, email, phone) VALUES ($1, $2, $3, $4)', [CNPJ, 'X Y', 'a@b.com.br', '4133334444']))
      .rejects.toSatisfy(hasCode('FA705'));
    // O app não lê as tabelas direto.
    expect(await asUser(platform, 'SELECT * FROM v_technical_responsible')).toEqual([]);
  });
});

describe('CSRT por UF', () => {
  it('cifrado, um por UF; muda a versão da credencial e avisa só os caixas da UF', async () => {
    const versionBefore = (await fiscalData(a.branch1, a.terminal1)).nfce.credential_version;
    expect(versionBefore).toMatch(/^[0-9a-f-]{36}:[0-9a-f-]{36}$/);
    const [{ r: first }] = await asTerminal(a.terminal1, 'SELECT app.terminal_nfce_credentials() AS r');
    expect(first).toMatchObject({ credential_version: versionBefore, csrt_id: null, encrypted_csrt: null });
    expect(await settings(a.admin, a.branch1)).toMatchObject({ terminals_ready: 1 });

    await expect(setCsrt(a.oneBranchUser, 'SP', 1)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setCsrt(platform, 'P', 1)).rejects.toSatisfy(hasCode('FA706'));
    await expect(setCsrt(platform, 'SP', 0)).rejects.toSatisfy(hasCode('FA706'));
    await expect(setCsrt(platform, 'SP', 100)).rejects.toSatisfy(hasCode('FA706'));
    await expect(setCsrt(platform, 'SP', 1, randomBytes(10))).rejects.toSatisfy(hasCode('FA706'));
    await expect(setCsrt(platform, 'SP', 1, randomBytes(1025))).rejects.toSatisfy(hasCode('FA706'));
    await expect(setCsrt(platform, 'SP', null)).rejects.toSatisfy(hasCode('FA706'));
    await expect(setCsrt(platform, 'SP', 1, null)).rejects.toSatisfy(hasCode('FA706'));

    const otherState = await changeXid(a.branch2);
    const sameState = await changeXid(a.branch1);
    const token = randomBytes(60);
    await setCsrt(platform, 'sp', 3, token);
    expect(await changeXid(a.branch1)).not.toBe(sameState);
    expect(await changeXid(a.branch2)).toBe(otherState);
    expect((await screen(platform)).csrt).toEqual([expect.objectContaining({ state: 'SP', csrt_id: 3 })]);
    // A tela nunca recebe o código, nem cifrado.
    expect(Object.keys((await screen(platform)).csrt[0]).sort()).toEqual(['csrt_id', 'state', 'updated_at']);

    // A versão ganha o CSRT: o caixa não está mais pronto até buscar de novo, e recebe o código.
    const version = (await fiscalData(a.branch1, a.terminal1)).nfce.credential_version;
    expect(version).toMatch(new RegExp(`^${versionBefore}:[0-9a-f-]{36}$`));
    expect(await settings(a.admin, a.branch1)).toMatchObject({ terminals_ready: 0 });
    const [{ r: delivered }] = await asTerminal(a.terminal1, 'SELECT app.terminal_nfce_credentials() AS r');
    // O PostgreSQL quebra o base64 em linhas; o Buffer da API aceita assim.
    expect({ ...delivered, encrypted_csrt: delivered.encrypted_csrt.replace(/\s/g, '') })
      .toMatchObject({ credential_version: version, csrt_state: 'SP', csrt_id: 3, encrypted_csrt: token.toString('base64') });
    expect(await settings(a.admin, a.branch1)).toMatchObject({ terminals_ready: 1 });
    const log = await asUser(a.admin, 'SELECT csrt_id FROM v_terminal_credential_delivery WHERE terminal_id = $1 ORDER BY created_at', [a.terminal1.id]);
    expect(log.map((row) => row.csrt_id !== null)).toEqual([false, true]);
    await expect(ownerPool.query('UPDATE terminal_credential_delivery SET csrt_id = NULL WHERE terminal_id = $1', [a.terminal1.id]))
      .rejects.toSatisfy(hasCode('FA104'));

    // NF-e da central: os dados e o código ainda cifrado da UF; outra UF só a identificação.
    const sp = (await asUser(a.admin, 'SELECT app.technical_responsible_for($1) AS r', ['SP']))[0].r;
    expect({ ...sp, encrypted_csrt: sp.encrypted_csrt.replace(/\s/g, '') }).toMatchObject({
      cnpj: CNPJ, csrt_state: 'SP', csrt_id: 3, encrypted_csrt: token.toString('base64'),
    });
    const sc = (await asUser(a.admin, 'SELECT app.technical_responsible_for($1) AS r', ['SC']))[0].r;
    expect(sc).toMatchObject({ cnpj: CNPJ });
    expect(sc.encrypted_csrt).toBeUndefined();
    await expect(asTerminal(a.terminal1, 'SELECT app.technical_responsible_for($1)', ['SP'])).rejects.toSatisfy(hasCode('FA002'));

    // Troca: o anterior sai de uso; a linha não muda de código.
    await setCsrt(platform, 'SP', 4);
    const { rows } = await ownerPool.query("SELECT csrt_id, deleted_at IS NULL AS active FROM technical_responsible_csrt WHERE state = 'SP' ORDER BY created_at");
    expect(rows.slice(-2)).toEqual([{ csrt_id: 3, active: false }, { csrt_id: 4, active: true }]);
    await expect(ownerPool.query("UPDATE technical_responsible_csrt SET csrt_id = 9 WHERE state = 'SP' AND deleted_at IS NULL"))
      .rejects.toSatisfy(hasCode('FA104'));
    expect(await settings(a.admin, a.branch1)).toMatchObject({ terminals_ready: 0 });

    // Retirado: a versão volta a ser só certificado e CSC (o caixa busca de novo, sem o CSRT).
    await asUser(platform, 'SELECT app.clear_technical_responsible_csrt($1)', ['SP']);
    expect((await fiscalData(a.branch1, a.terminal1)).nfce.credential_version).toBe(versionBefore);
    expect((await screen(platform)).csrt).toEqual([]);
  });
});
