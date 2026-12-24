import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Contador e envio dos XML: a empresa do grupo A tem a conta de e-mail na filial 2; o contador recebe
// o mês anterior a partir do dia configurado, uma vez só, e a retaguarda pode mandar de novo.

let a;
let b;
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
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), async (c) => (await c.query(sql, params)).rows[0]?.x);
const asWorker = (worker, sql, params = []) =>
  committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), async (c) => (await c.query(sql, params)).rows);
const save = (user, company, data) => asUser(user, 'SELECT app.accountant_save($1, $2::jsonb) AS x', [company, JSON.stringify(data)]);
const list = async (user) => (await asUser(user, 'SELECT app.accountant_list() AS x')).companies;
const DATA = {
  name: ' Escritório Contábil Modelo ', document: '11.222.333/0001-81', crc: 'pr-012345/o', phone: '(41) 99999-0000',
  emails: ['Fiscal@Contabil.com.br ', 'socio@contabil.com.br', 'fiscal@contabil.com.br', ''], auto_send: true, send_day: 5,
  kinds: ['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported'], sender_branch_id: null,
};
const mailAccount = (branch, address) => ownerPool.query(
  `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port, encrypted_password, password_set_at)
   VALUES ($1, $2, $3, 'smtp.exemplo.com.br', 465, 'imap.exemplo.com.br', 993, $4, now())`, [a.group.id, branch.id, address, randomBytes(48)]);
/** A exportação do envio, como se a rotina de XML tivesse terminado. */
const exportDone = (dispatch, parts, documents = parts * 10) => ownerPool.query(
  `UPDATE xml_export SET status = 'done', parts = $2, documents = $3, bytes = $2 * 1000, started_at = now(), finished_at = now()
    WHERE id = (SELECT xml_export_id FROM accountant_dispatch WHERE id = $1)`, [dispatch, parts, documents]);
const claim = () => asWorker('mail', 'SELECT * FROM app.accountant_dispatch_claim()');
/** Só os envios deste teste: a fila é da plataforma inteira. */
async function claimMine(id) {
  for (let i = 0; i < 30; i += 1) {
    const [row] = await claim();
    if (!row) return null;
    if (row.id === id) return row;
  }
  return null;
}
const dispatchOf = async (id) => (await ownerPool.query('SELECT * FROM accountant_dispatch WHERE id = $1', [id])).rows[0];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});

afterAll(async () => {
  // Nada deste teste fica nas filas da plataforma.
  const groups = [a.group.id, b.group.id];
  await ownerPool.query("UPDATE accountant_dispatch SET status = 'failed', finished_at = now() WHERE status IN ('preparing', 'sending') AND economic_group_id = ANY ($1)", [groups]);
  await ownerPool.query("UPDATE xml_export SET status = 'failed', finished_at = now() WHERE status IN ('queued', 'running') AND economic_group_id = ANY ($1)", [groups]);
  await ownerPool.query('UPDATE accountant SET auto_send = false WHERE economic_group_id = ANY ($1)', [groups]);
  await closePools();
});

describe('contador e envio dos XML', () => {
  it('cadastro: só quem tem a permissão em todas as filiais da empresa, com os dados conferidos', async () => {
    await expect(list(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(save(a.oneBranchUser, a.company.id, DATA)).rejects.toSatisfy(hasCode('FA002'));
    await expect(save(a.admin, b.company.id, DATA)).rejects.toSatisfy(hasCode('FA002'));
    // A permissão numa filial só não basta: o contador é da empresa inteira.
    const role = (await ownerPool.query("INSERT INTO role (economic_group_id, name) VALUES ($1, 'CUIDA DO CONTADOR') RETURNING id", [a.group.id])).rows[0].id;
    await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'accountant.manage'", [role]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [a.oneBranchUser.id, role]);
    await expect(save(a.oneBranchUser, a.company.id, DATA)).rejects.toSatisfy(hasCode('FA002'));

    await expect(save(a.admin, a.company.id, { ...DATA, emails: [] })).rejects.toSatisfy(hasCode('FA425'));
    await expect(save(a.admin, a.company.id, { ...DATA, emails: ['sem-arroba'] })).rejects.toSatisfy(hasCode('FA425'));
    await expect(save(a.admin, a.company.id, { ...DATA, emails: ['a@x.com', 'b@x.com', 'c@x.com', 'd@x.com', 'e@x.com', 'f@x.com'] })).rejects.toSatisfy(hasCode('FA425'));
    await expect(save(a.admin, a.company.id, { ...DATA, name: 'X' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(save(a.admin, a.company.id, { ...DATA, document: '11.222.333/0001-80' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(save(a.admin, a.company.id, { ...DATA, send_day: 29 })).rejects.toSatisfy(hasCode('FA005'));
    await expect(save(a.admin, a.company.id, { ...DATA, kinds: ['tudo'] })).rejects.toSatisfy(hasCode('FA005'));
    await expect(save(a.admin, a.company.id, { ...DATA, phone: '123' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(save(a.admin, a.company.id, { ...DATA, auto_send: 'sim' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(save(a.admin, a.company.id, { ...DATA, sender_branch_id: b.branch1.id })).rejects.toSatisfy(hasCode('FA005'));

    await save(a.admin, a.company.id, DATA);
    const [company] = await list(a.admin);
    expect(company).toMatchObject({ id: a.company.id, name: a.company.trade_name, senders: [], dispatches: [] });
    // Nome e CRC em maiúsculas; documento e telefone só com dígitos; e-mails em minúsculas, sem repetir.
    expect(company.accountant).toEqual({
      name: 'ESCRITÓRIO CONTÁBIL MODELO', document: '11222333000181', crc: 'PR-012345/O', phone: '41999990000',
      emails: ['fiscal@contabil.com.br', 'socio@contabil.com.br'], auto_send: true, send_day: 5,
      kinds: ['events', 'imported', 'nfce', 'nfe', 'purchases', 'sefaz'], sender_branch_id: null,
    });
    // Gravar de novo altera o mesmo cadastro.
    await save(a.admin, a.company.id, { ...DATA, document: '', crc: '', phone: '', kinds: ['nfce'], send_day: 3 });
    expect((await list(a.admin))[0].accountant).toMatchObject({ document: null, crc: null, phone: null, kinds: ['nfce'], send_day: 3 });
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM accountant WHERE company_id = $1', [a.company.id])).rows[0].n).toBe(1);
  });

  it('enviar agora: precisa do contador e de uma conta de e-mail; um envio por mês de cada vez', async () => {
    await expect(asUser(b.admin, "SELECT app.accountant_send_now($1, '2026-11-01') AS x", [b.company.id])).rejects.toSatisfy(hasCode('FA428'));
    await expect(asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-11-01') AS x", [a.company.id])).rejects.toSatisfy(hasCode('FA426'));
    await mailAccount(a.branch2, 'filial2@farmacia.com.br');
    expect((await list(a.admin))[0].senders).toEqual([{ id: a.branch2.id, name: a.branch2.name, address: 'filial2@farmacia.com.br' }]);
    await expect(asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-11-15') AS x", [a.company.id])).rejects.toSatisfy(hasCode('FA005'));
    await expect(asUser(a.admin, "SELECT app.accountant_send_now($1, '2999-01-01') AS x", [a.company.id])).rejects.toSatisfy(hasCode('FA005'));
    await expect(asUser(a.oneBranchUser, "SELECT app.accountant_send_now($1, '2026-11-01') AS x", [a.company.id])).rejects.toSatisfy(hasCode('FA002'));

    const id = await asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-11-01') AS x", [a.company.id]);
    await expect(asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-11-01') AS x", [a.company.id])).rejects.toSatisfy(hasCode('FA427'));
    // A exportação nasce junto: o mês inteiro, todas as filiais da empresa, os tipos do cadastro, em partes de e-mail.
    const exported = (await ownerPool.query('SELECT e.* FROM xml_export e JOIN accountant_dispatch d ON d.xml_export_id = e.id WHERE d.id = $1', [id])).rows[0];
    expect(exported).toMatchObject({ origin: 'accountant', status: 'queued', kinds: ['nfce'], requested_by: null, company_id: a.company.id });
    expect(exported.branch_ids.sort()).toEqual([a.branch1.id, a.branch2.id, a.branchFree.id].sort());
    expect([exported.date_from.toISOString().slice(0, 10), exported.date_to.toISOString().slice(0, 10)].join(' ')).toMatch(/^2026-1[01]-\d\d 2026-1[12]-\d\d$/);
    expect((await ownerPool.query("SELECT date_from::text AS f, date_to::text AS t FROM xml_export WHERE id = $1", [exported.id])).rows[0]).toEqual({ f: '2026-11-01', t: '2026-11-30' });
    const job = (await asWorker('xml_export', 'SELECT app.xml_export_claim() AS x')).map((r) => r.x).find((j) => j?.id === exported.id);
    if (job) expect(job.part_bytes).toBe(15 * 1024 * 1024);

    // Enquanto o arquivo não fica pronto, não há o que enviar.
    expect(await claimMine(id)).toBeNull();
    await expect(asUser(a.admin, 'SELECT * FROM app.accountant_dispatch_claim()')).rejects.toSatisfy(hasCode('FA002'));
    await ownerPool.query("UPDATE xml_export SET status = 'running', started_at = now() WHERE id = $1 AND status = 'queued'", [exported.id]);
    await exportDone(id, 2, 25);
    const mail = await claimMine(id);
    expect(mail).toMatchObject({
      id, export_id: exported.id, company_name: a.company.trade_name, to_addresses: ['fiscal@contabil.com.br', 'socio@contabil.com.br'], parts: 2, documents: 25,
      file_names: [`xml-${a.company.cnpj_root}-2026-11-parte-1-de-2.zip`, `xml-${a.company.cnpj_root}-2026-11-parte-2-de-2.zip`],
      branch_id: a.branch2.id, from_address: 'filial2@farmacia.com.br', smtp_host: 'smtp.exemplo.com.br', smtp_port: 465,
    });
    expect(Buffer.isBuffer(mail.encrypted_password)).toBe(true);
    expect(mail.parts_sent).toBe(0);
    // Reservado: ninguém pega de novo.
    expect(await claimMine(id)).toBeNull();

    // Falhou duas vezes e deu certo na terceira.
    await asWorker('mail', 'SELECT app.accountant_dispatch_result($1, false, $2)', [id, 'O servidor recusou o anexo']);
    expect(await dispatchOf(id)).toMatchObject({ status: 'preparing', attempts: 1, last_error: 'O servidor recusou o anexo', finished_at: null });
    expect(await claimMine(id)).toBeNull(); // espera 30 minutos
    await ownerPool.query('UPDATE accountant_dispatch SET next_attempt_at = now() WHERE id = $1', [id]);
    expect(await claimMine(id)).toMatchObject({ id, parts_sent: 0 });
    // A primeira parte saiu e a segunda falhou: a nova tentativa continua da segunda.
    await asWorker('mail', 'SELECT app.accountant_dispatch_progress($1, 1)', [id]);
    await asWorker('mail', 'SELECT app.accountant_dispatch_result($1, false, $2)', [id, 'Falha no envio']);
    await ownerPool.query('UPDATE accountant_dispatch SET next_attempt_at = now(), attempts = 1 WHERE id = $1', [id]);
    expect(await claimMine(id)).toMatchObject({ id, parts: 2, parts_sent: 1 });
    await expect(asUser(a.admin, 'SELECT app.accountant_dispatch_progress($1, 2) AS x', [id])).rejects.toSatisfy(hasCode('FA002'));
    await asWorker('mail', 'SELECT app.accountant_dispatch_result($1, true, NULL)', [id]);
    expect(await dispatchOf(id)).toMatchObject({ status: 'sent', attempts: 2, last_error: null });
    const [dispatch] = (await list(a.admin))[0].dispatches;
    expect(dispatch).toMatchObject({ id, period: '2026-11-01', trigger: 'manual', status: 'sent', documents: 25, parts: 2, user_name: a.admin.name,
      to: ['fiscal@contabil.com.br', 'socio@contabil.com.br'] });
    // Mandar de novo o mesmo mês é permitido depois que o anterior terminou.
    const again = await asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-11-01') AS x", [a.company.id]);
    await exportDone(again, 0, 0);
    await claim();
    expect(await dispatchOf(again)).toMatchObject({ status: 'empty' });
  });

  it('três falhas seguidas, arquivo que não pôde ser montado e conta com a senha recusada', async () => {
    const id = await asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-10-01') AS x", [a.company.id]);
    await exportDone(id, 1);
    for (let attempt = 1; attempt <= 3; attempt += 1) {
      await ownerPool.query('UPDATE accountant_dispatch SET next_attempt_at = now() WHERE id = $1', [id]);
      expect(await claimMine(id)).toMatchObject({ id, file_names: [`xml-${a.company.cnpj_root}-2026-10.zip`] });
      await asWorker('mail', 'SELECT app.accountant_dispatch_result($1, false, $2)', [id, 'Falha no envio']);
    }
    expect(await dispatchOf(id)).toMatchObject({ status: 'failed', attempts: 3, last_error: 'Falha no envio' });

    const broken = await asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-09-01') AS x", [a.company.id]);
    await ownerPool.query("UPDATE xml_export SET status = 'failed', error_code = 'FA422', finished_at = now() WHERE id = (SELECT xml_export_id FROM accountant_dispatch WHERE id = $1)", [broken]);
    await claim();
    expect(await dispatchOf(broken)).toMatchObject({ status: 'failed', last_error: 'O arquivo dos XML não pôde ser montado' });

    // A conta da filial teve a senha recusada depois do pedido: o envio espera e, sem conta, acaba falhando.
    const waiting = await asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-08-01') AS x", [a.company.id]);
    await exportDone(waiting, 1);
    await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = now() WHERE branch_id = $1', [a.branch2.id]);
    await expect(asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-07-01') AS x", [a.company.id])).rejects.toSatisfy(hasCode('FA426'));
    expect(await claimMine(waiting)).toBeNull();
    expect(await dispatchOf(waiting)).toMatchObject({ status: 'preparing', attempts: 1, last_error: 'A empresa não tem filial com e-mail pronto para enviar' });
    // Senha corrigida: volta a enviar. A filial preferida, quando tem conta, é a que envia.
    await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = NULL WHERE branch_id = $1', [a.branch2.id]);
    await mailAccount(a.branch1, 'filial1@farmacia.com.br');
    await ownerPool.query('UPDATE accountant_dispatch SET next_attempt_at = now() WHERE id = $1', [waiting]);
    expect(await claimMine(waiting)).toMatchObject({ id: waiting, branch_id: a.branch1.id, from_address: 'filial1@farmacia.com.br' });
    await asWorker('mail', 'SELECT app.accountant_dispatch_result($1, true, NULL)', [waiting]);
    await save(a.admin, a.company.id, { ...DATA, send_day: 5, sender_branch_id: a.branch2.id });
    const chosen = await asUser(a.admin, "SELECT app.accountant_send_now($1, '2026-07-01') AS x", [a.company.id]);
    await exportDone(chosen, 1);
    expect(await claimMine(chosen)).toMatchObject({ id: chosen, branch_id: a.branch2.id });
    await asWorker('mail', 'SELECT app.accountant_dispatch_result($1, true, NULL)', [chosen]);
  });

  it('rotina do mês: a partir do dia configurado, o mês anterior, uma vez só', async () => {
    const due = async (now) => (await asWorker('mail', 'SELECT app.accountant_run_due($1::timestamptz) AS x', [now]))[0].x;
    const scheduled = async () => (await ownerPool.query(
      "SELECT period::text AS period, status FROM accountant_dispatch WHERE company_id = $1 AND trigger = 'schedule' ORDER BY period", [a.company.id])).rows;
    await expect(asUser(a.admin, 'SELECT app.accountant_run_due(now()) AS x')).rejects.toSatisfy(hasCode('FA002'));
    // Dia 4 (o cadastro manda no dia 5): ainda não. Outras empresas da base podem estar na conta.
    await due('2027-02-04T07:30:00Z');
    expect(await scheduled()).toEqual([]);
    // Dia 5 às 04:30 de Brasília: janeiro inteiro.
    expect((await due('2027-02-05T07:30:00Z')).changed).toBeGreaterThanOrEqual(1);
    expect(await scheduled()).toEqual([{ period: '2027-01-01', status: 'preparing' }]);
    const exported = (await ownerPool.query(
      "SELECT e.date_from::text AS f, e.date_to::text AS t, e.origin, e.kinds FROM xml_export e JOIN accountant_dispatch d ON d.xml_export_id = e.id WHERE d.company_id = $1 AND d.trigger = 'schedule'", [a.company.id])).rows[0];
    expect(exported).toEqual({ f: '2027-01-01', t: '2027-01-31', origin: 'accountant', kinds: ['events', 'imported', 'nfce', 'nfe', 'purchases', 'sefaz'] });
    // No dia seguinte e no fim do mês não repete; no mês seguinte, se a rotina só rodou no dia 20, manda mesmo assim.
    await due('2027-02-06T07:30:00Z');
    await due('2027-02-28T07:30:00Z');
    expect(await scheduled()).toHaveLength(1);
    await due('2027-03-20T07:30:00Z');
    expect((await scheduled()).map((r) => r.period)).toEqual(['2027-01-01', '2027-02-01']);

    // Envio automático desligado não entra; empresa sem conta de e-mail conta como falha e fica para o dia seguinte.
    await save(a.admin, a.company.id, { ...DATA, auto_send: false });
    await due('2027-04-10T07:30:00Z');
    expect(await scheduled()).toHaveLength(2);
    await save(a.admin, a.company.id, { ...DATA, auto_send: true });
    await ownerPool.query('UPDATE branch_mail_account SET deleted_at = now() WHERE economic_group_id = $1', [a.group.id]);
    expect((await due('2027-04-10T07:30:00Z')).failed).toBeGreaterThanOrEqual(1);
    expect(await scheduled()).toHaveLength(2);
  });
});
