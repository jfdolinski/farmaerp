import { createHash, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser } from './helpers.mjs';

// Cadastro na tela de entrada ("Cadastre-se"): pedido sem login, fila de e-mail pela conta da filial
// do CNPJ, link de 48 horas guardado só como resumo, confirmação e lista do administrador da plataforma.

let a;
let b;
let platform;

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
/** Sem sessão, como a tela de entrada. */
const asAnonymous = (sql, params) => run((c) => setUser(c, null), sql, params);
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asMail = (sql, params) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'mail', true)"), sql, params);

const email = () => `pessoa${randomInt(1e9)}@exemplo.test`;
const person = (overrides = {}) => ({ cnpj: a.branch1.cnpj, email: email(), name: 'Maria  de   Souza', whatsapp: '(41) 99999-0000', ...overrides });
const signup = (data) => asAnonymous('SELECT app.signup_request($1::jsonb)', [JSON.stringify(data)]);
const rowsOf = (address) => ownerPool.query('SELECT * FROM signup_request WHERE email = $1 ORDER BY created_at, id', [address]).then((r) => r.rows);
const claim = () => asMail('SELECT * FROM app.signup_email_claim(100)');
const result = (id, ok, error = null) => asMail('SELECT app.signup_email_result($1, $2, $3) AS s', [id, ok, error]).then((r) => r[0].s);
const confirm = (token) => asAnonymous('SELECT app.signup_confirm($1) AS r', [token]).then((r) => r[0].r);
const sha = (text) => createHash('sha256').update(text, 'utf8').digest('hex');

/** Conta de e-mail da filial, com ou sem a senha gravada. */
function mailAccount(group, branch, withPassword = true) {
  return ownerPool.query(
    `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                      encrypted_password, password_set_at)
     VALUES ($1, $2, 'loja@farmacia.test', 'smtp.farmacia.test', 587, 'imap.farmacia.test', 993, $3, $4)`,
    [group.id, branch.id, withPassword ? Buffer.alloc(40, 4) : null, withPassword ? new Date() : null],
  );
}

/** Cadastro novo já com o e-mail enviado: devolve a linha e o link. */
async function sentSignup(overrides = {}) {
  const data = person(overrides);
  await signup(data);
  const mine = (await claim()).find((mail) => mail.to_address === data.email);
  expect(mine).toBeDefined();
  expect(await result(mine.id, true)).toBe('sent');
  return { id: mine.id, token: mine.token, email: data.email };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  platform = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, 'Plataforma'])).rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
  await mailAccount(a.group, a.branch1);
  await mailAccount(a.group, a.branch2, false);
  await mailAccount(b.group, b.branch1);
  // Fila limpa: sobras de outra execução não entram na conta.
  await ownerPool.query("UPDATE signup_request SET status = 'failed' WHERE status = 'pending'");
});

afterAll(closePools);

describe('pedido de cadastro', () => {
  it('CNPJ de filial cliente com e-mail: entra na fila, com os dados limpos', async () => {
    const data = person({ email: `  ${email().toUpperCase()} `, cnpj: a.branch1.cnpj.replace(/^(\d{2})(\d{3})(\d{3})(\d{4})(\d{2})$/, '$1.$2.$3/$4-$5') });
    await signup(data);
    const [row] = await rowsOf(data.email.trim().toLowerCase());
    expect(row).toMatchObject({
      cnpj: a.branch1.cnpj, name: 'Maria de Souza', whatsapp: '41999990000', status: 'pending',
      branch_id: a.branch1.id, economic_group_id: a.group.id, token_hash: null, attempts: 0,
    });
  });

  it('nome com acento, apóstrofo, ponto e hífen é aceito', async () => {
    const data = person({ name: "José D'Ávila Jr. Souza-Lima" });
    await signup(data);
    expect((await rowsOf(data.email))[0].name).toBe("José D'Ávila Jr. Souza-Lima");
  });

  it('WhatsApp com 55 na frente fica só com DDD e número', async () => {
    const data = person({ whatsapp: '+55 41 3333-4444' });
    await signup(data);
    expect((await rowsOf(data.email))[0].whatsapp).toBe('4133334444');
  });

  it('CNPJ válido que não é cliente: fica registrado, sem e-mail', async () => {
    const data = person({ cnpj: branchCnpj(randomRoot()) });
    await signup(data);
    const [row] = await rowsOf(data.email);
    expect(row).toMatchObject({ status: 'unknown_cnpj', branch_id: null, economic_group_id: null });
    expect((await claim()).some((mail) => mail.to_address === data.email)).toBe(false);
  });

  it('filial sem conta de e-mail, ou com a conta sem senha: registrado, sem envio', async () => {
    const semConta = person({ cnpj: a.branchFree.cnpj });
    const semSenha = person({ cnpj: a.branch2.cnpj });
    await signup(semConta);
    await signup(semSenha);
    expect((await rowsOf(semConta.email))[0]).toMatchObject({ status: 'no_mail', branch_id: a.branchFree.id });
    expect((await rowsOf(semSenha.email))[0]).toMatchObject({ status: 'no_mail', branch_id: a.branch2.id });
  });

  it('a função não devolve nada, seja o CNPJ cliente ou não', async () => {
    const cliente = await signup(person());
    const desconhecido = await signup(person({ cnpj: branchCnpj(randomRoot()) }));
    expect(cliente).toEqual([{ signup_request: '' }]);
    expect(desconhecido).toEqual(cliente);
  });

  it('o mesmo e-mail para o mesmo CNPJ em seguida não repete', async () => {
    const data = person();
    await signup(data);
    await signup(data);
    await signup({ ...data, name: 'Outro Nome' });
    expect(await rowsOf(data.email)).toHaveLength(1);
    // Para outro CNPJ, é outro cadastro.
    await signup({ ...data, cnpj: b.branch1.cnpj });
    expect(await rowsOf(data.email)).toHaveLength(2);
  });

  it('recusa CNPJ, e-mail, nome e WhatsApp inválidos, cada um com o seu código', async () => {
    await expect(signup(person({ cnpj: '11111111111111' }))).rejects.toSatisfy(hasCode('FA211'));
    await expect(signup(person({ cnpj: '' }))).rejects.toSatisfy(hasCode('FA211'));
    await expect(signup(person({ email: 'sem-arroba' }))).rejects.toSatisfy(hasCode('FA240'));
    await expect(signup(person({ email: `${'x'.repeat(250)}@a.test` }))).rejects.toSatisfy(hasCode('FA240'));
    await expect(signup(person({ name: ' M ' }))).rejects.toSatisfy(hasCode('FA241'));
    await expect(signup(person({ name: 'x'.repeat(121) }))).rejects.toSatisfy(hasCode('FA241'));
    // O nome vai no e-mail: nada de endereço ou recado nele.
    await expect(signup(person({ name: 'Acesse http://golpe.test' }))).rejects.toSatisfy(hasCode('FA241'));
    await expect(signup(person({ name: 'Maria <b>' }))).rejects.toSatisfy(hasCode('FA241'));
    await expect(signup(person({ name: 'Ganhe 100 reais' }))).rejects.toSatisfy(hasCode('FA241'));
    await expect(signup(person({ whatsapp: '99999-0000' }))).rejects.toSatisfy(hasCode('FA242'));
    await expect(signup(person({ whatsapp: '041999990000' }))).rejects.toSatisfy(hasCode('FA242'));
    await expect(signup({})).rejects.toSatisfy(hasCode('FA211'));
  });

  it('a filial envia no máximo 20 cadastros por hora; o que passa fica registrado como limitado', async () => {
    const before = await ownerPool.query(
      "SELECT count(*)::int AS n FROM signup_request WHERE branch_id = $1 AND status IN ('pending', 'sent', 'confirmed', 'failed') AND created_at > now() - interval '1 hour'",
      [b.branch1.id],
    );
    const addresses = [];
    for (let i = before.rows[0].n; i < 21; i += 1) {
      const data = person({ cnpj: b.branch1.cnpj });
      addresses.push(data.email);
      await signup(data);
    }
    const last = (await rowsOf(addresses.at(-1)))[0];
    const previous = (await rowsOf(addresses.at(-2)))[0];
    expect(last.status).toBe('limited');
    expect(previous.status).toBe('pending');
    expect((await claim()).some((mail) => mail.to_address === addresses.at(-1))).toBe(false);
  });
});

describe('fila de e-mail', () => {
  it('só a rotina de e-mail pega a fila e grava o resultado', async () => {
    await expect(asAnonymous('SELECT * FROM app.signup_email_claim(10)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT * FROM app.signup_email_claim(10)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(platform, 'SELECT * FROM app.signup_email_claim(10)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.signup_email_result($1, true, NULL)', [a.admin.id])).rejects.toSatisfy(hasCode('FA002'));
  });

  it('entrega o destinatário, a loja, a conta da filial e um link; guarda só o resumo, com 48 horas', async () => {
    const data = person();
    await signup(data);
    const mine = (await claim()).find((mail) => mail.to_address === data.email);
    expect(mine).toMatchObject({
      branch_id: a.branch1.id, person_name: 'Maria de Souza', company_name: 'Empresa A',
      from_address: 'loja@farmacia.test', smtp_host: 'smtp.farmacia.test', smtp_port: 587,
    });
    expect(mine.token).toMatch(/^[0-9a-f]{64}$/);
    const [row] = await rowsOf(data.email);
    expect(row.token_hash).toBe(sha(mine.token));
    expect(row.token_hash).not.toBe(mine.token);
    expect(row.attempts).toBe(1);
    const hours = (new Date(row.token_expires_at) - Date.now()) / 3_600_000;
    expect(hours).toBeGreaterThan(47.9);
    expect(hours).toBeLessThan(48.1);
    // Já pego: não sai de novo na mesma hora.
    expect((await claim()).some((mail) => mail.to_address === data.email)).toBe(false);
  });

  it('enviado: fica como enviado; antes disso o link ainda não confirma', async () => {
    const data = person();
    await signup(data);
    const mine = (await claim()).find((mail) => mail.to_address === data.email);
    await expect(confirm(mine.token)).rejects.toSatisfy(hasCode('FA243'));
    expect(await result(mine.id, true)).toBe('sent');
    const [row] = await rowsOf(data.email);
    expect(row.status).toBe('sent');
    expect(row.sent_at).not.toBeNull();
    // Resultado repetido não muda nada.
    expect(await result(mine.id, false, 'falha tardia')).toBe('sent');
  });

  it('falha: tenta de novo com outro link, até 5 vezes; depois fica como não enviado', async () => {
    const data = person();
    await signup(data);
    const tokens = new Set();
    for (let attempt = 1; attempt <= 5; attempt += 1) {
      await ownerPool.query('UPDATE signup_request SET next_attempt_at = now() WHERE email = $1', [data.email]);
      const mine = (await claim()).find((mail) => mail.to_address === data.email);
      expect(mine, `tentativa ${attempt}`).toBeDefined();
      tokens.add(mine.token);
      expect(await result(mine.id, false, `  erro ${attempt}  `)).toBe(attempt < 5 ? 'pending' : 'failed');
    }
    expect(tokens.size).toBe(5);
    const [row] = await rowsOf(data.email);
    expect(row).toMatchObject({ status: 'failed', attempts: 5, last_error: 'erro 5', sent_at: null });
    await ownerPool.query('UPDATE signup_request SET next_attempt_at = now() WHERE email = $1', [data.email]);
    expect((await claim()).some((mail) => mail.to_address === data.email)).toBe(false);
  });

  it('senha da conta recusada: o cadastro não perde a tentativa e espera a conta voltar', async () => {
    const data = person({ cnpj: b.branch1.cnpj });
    await ownerPool.query("UPDATE signup_request SET status = 'failed' WHERE branch_id = $1 AND status = 'pending'", [b.branch1.id]);
    await ownerPool.query("UPDATE signup_request SET deleted_at = now() WHERE branch_id = $1 AND status IN ('failed', 'limited')", [b.branch1.id]);
    await signup(data);
    const mine = (await claim()).find((mail) => mail.to_address === data.email);
    expect(mine).toBeDefined();
    await asMail('SELECT app.mail_auth_failed($1, $2)', [b.branch1.id, mine.id]);
    const [row] = await rowsOf(data.email);
    expect(row).toMatchObject({ status: 'pending', attempts: 0 });
    expect(row.last_error).toContain('recusou');
    // Conta parada: nada sai dela.
    expect((await claim()).some((mail) => mail.to_address === data.email)).toBe(false);
    await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = NULL WHERE branch_id = $1', [b.branch1.id]);
    expect((await claim()).some((mail) => mail.to_address === data.email)).toBe(true);
  });
});

describe('finalizar pelo link', () => {
  it('confirma, devolve só o primeiro nome e repetir o link dá o mesmo resultado', async () => {
    const { token, email: address } = await sentSignup();
    expect(await confirm(token)).toEqual({ name: 'Maria' });
    const [row] = await rowsOf(address);
    expect(row.status).toBe('confirmed');
    expect(row.confirmed_at).not.toBeNull();
    expect(await confirm(token)).toEqual({ name: 'Maria' });
    expect((await rowsOf(address))[0].confirmed_at).toEqual(row.confirmed_at);
  });

  it('link desconhecido, malformado ou vazio: FA243', async () => {
    await expect(confirm('f'.repeat(64))).rejects.toSatisfy(hasCode('FA243'));
    await expect(confirm('abc')).rejects.toSatisfy(hasCode('FA243'));
    await expect(confirm("' OR 1=1 --")).rejects.toSatisfy(hasCode('FA243'));
    await expect(confirm(null)).rejects.toSatisfy(hasCode('FA243'));
  });

  it('o resumo guardado no banco não serve como link', async () => {
    const { email: address } = await sentSignup();
    const [row] = await rowsOf(address);
    await expect(confirm(row.token_hash)).rejects.toSatisfy(hasCode('FA243'));
  });

  it('link vencido (48 horas): FA243, e o cadastro continua só como enviado', async () => {
    const { token, email: address } = await sentSignup();
    await ownerPool.query("UPDATE signup_request SET token_expires_at = now() - interval '1 minute' WHERE email = $1", [address]);
    await expect(confirm(token)).rejects.toSatisfy(hasCode('FA243'));
    expect((await rowsOf(address))[0].status).toBe('sent');
  });

  it('o cadastro não cria usuário nem dá acesso', async () => {
    const { token, email: address } = await sentSignup();
    await confirm(token);
    const { rows } = await ownerPool.query('SELECT 1 FROM user_account WHERE email = $1', [address]);
    expect(rows).toHaveLength(0);
  });
});

describe('quem lê os cadastros', () => {
  it('o administrador da plataforma vê a lista, com o cliente e a filial', async () => {
    const { email: address } = await sentSignup();
    const unknown = person({ cnpj: branchCnpj(randomRoot()) });
    await signup(unknown);
    const list = await asUser(platform, 'SELECT * FROM app.list_signup_requests(1000)');
    expect(list.find((row) => row.email === address)).toMatchObject({
      cnpj: a.branch1.cnpj, name: 'Maria de Souza', whatsapp: '41999990000', status: 'sent',
      client_name: 'Grupo A', branch_name: 'Filial A 1',
    });
    expect(list.find((row) => row.email === unknown.email)).toMatchObject({ status: 'unknown_cnpj', client_name: null, branch_name: null });
    // Do mais novo para o mais antigo, sem o resumo do link.
    expect(list[0].email).toBe(unknown.email);
    expect(Object.keys(list[0])).not.toContain('token_hash');
  });

  it('administrador de cliente, usuário comum e quem não entrou não veem', async () => {
    await expect(asUser(a.admin, 'SELECT * FROM app.list_signup_requests(10)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.oneBranchUser, 'SELECT * FROM app.list_signup_requests(10)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asAnonymous('SELECT * FROM app.list_signup_requests(10)')).rejects.toSatisfy(hasCode('FA002'));
  });

  it('a tabela e a view não mostram nenhuma linha para a API, nem para o administrador da plataforma', async () => {
    await sentSignup();
    for (const user of [platform, a.admin]) {
      expect(await asUser(user, 'SELECT count(*)::int AS n FROM signup_request')).toEqual([{ n: 0 }]);
      expect(await asUser(user, 'SELECT count(*)::int AS n FROM v_signup_request')).toEqual([{ n: 0 }]);
    }
    expect(await asAnonymous('SELECT count(*)::int AS n FROM signup_request')).toEqual([{ n: 0 }]);
  });

  it('a API não grava direto na tabela', async () => {
    await expect(asUser(platform, "UPDATE signup_request SET status = 'confirmed'")).rejects.toMatchObject({ code: '42501' });
    await expect(asAnonymous(
      "INSERT INTO signup_request (cnpj, email, name, whatsapp, status) VALUES ($1, 'x@y.test', 'Fulano', '41999990000', 'unknown_cnpj')",
      [a.branch1.cnpj],
    )).rejects.toMatchObject({ code: '42501' });
  });

  it('CNPJ, e-mail, nome e WhatsApp do cadastro não mudam depois de gravados', async () => {
    const { id } = await sentSignup();
    await expect(ownerPool.query("UPDATE signup_request SET email = 'outro@exemplo.test' WHERE id = $1", [id])).rejects.toBeDefined();
    await expect(ownerPool.query("UPDATE signup_request SET whatsapp = '41888880000' WHERE id = $1", [id])).rejects.toBeDefined();
  });
});

// Parte 2 (0163): retenção de 90 dias e aviso de cadastro novo ao administrador da plataforma.

/** Cadastro gravado direto, com a data no passado (pela função, a data é sempre agora). */
async function oldSignup({ days, status = 'sent', notice = 'none', branch = a.branch1, group = a.group } = {}) {
  const address = email();
  const token = createHash('sha256').update(address).digest('hex');
  const withToken = status === 'sent' || status === 'confirmed';
  const { rows: [row] } = await ownerPool.query(
    `INSERT INTO signup_request (cnpj, email, name, whatsapp, economic_group_id, branch_id, status, notice_status,
                                 token_hash, token_expires_at, sent_at, confirmed_at, last_error, created_at)
     VALUES ($1, $2, 'Pessoa Antiga', '41999990000', $3, $4, $5, $6, $7, $8, $9, $10, $11, now() - make_interval(days => $12))
     RETURNING id`,
    [branch.cnpj, address, group.id, branch.id, status, notice,
      withToken ? sha(token) : null, withToken ? new Date(Date.now() + 3_600_000) : null,
      withToken ? new Date() : null, status === 'confirmed' ? new Date() : null,
      status === 'failed' ? 'erro antigo' : null, days],
  );
  return { id: row.id, email: address, token };
}
const byId = (id) => ownerPool.query('SELECT * FROM signup_request WHERE id = $1', [id]).then((r) => r.rows[0]);
const purge = () => asMail('SELECT app.signup_purge() AS n').then((r) => r[0].n);
const noticeClaim = () => asMail('SELECT * FROM app.signup_notice_claim(1000)');
const noticeResult = (ids, ok, error = null) => asMail('SELECT app.signup_notice_result($1::uuid[], $2, $3)', [ids, ok, error]);

describe('retenção de 90 dias', () => {
  it('só a rotina de e-mail roda a retenção', async () => {
    await expect(asAnonymous('SELECT app.signup_purge()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(platform, 'SELECT app.signup_purge()')).rejects.toSatisfy(hasCode('FA002'));
  });

  it('com mais de 90 dias, somem o nome, o e-mail, o WhatsApp e o resumo do link; o resto fica', async () => {
    const old = await oldSignup({ days: 91, status: 'confirmed' });
    const recent = await oldSignup({ days: 89, status: 'sent' });
    expect(await purge()).toBeGreaterThanOrEqual(1);
    const row = await byId(old.id);
    expect(row).toMatchObject({
      name: null, email: null, whatsapp: null, token_hash: null, token_expires_at: null,
      status: 'confirmed', cnpj: a.branch1.cnpj, branch_id: a.branch1.id,
    });
    expect(row.anonymized_at).not.toBeNull();
    expect(row.confirmed_at).not.toBeNull();
    // Com 89 dias, nada muda.
    expect(await byId(recent.id)).toMatchObject({ name: 'Pessoa Antiga', email: recent.email, anonymized_at: null });
    // Rodar de novo não mexe no que já foi tratado.
    await purge();
    expect((await byId(old.id)).anonymized_at).toEqual(row.anonymized_at);
  });

  it('o que ainda esperava envio deixa de esperar, e o erro guardado some', async () => {
    const waiting = await oldSignup({ days: 120, status: 'pending', notice: 'pending' });
    const failed = await oldSignup({ days: 120, status: 'failed' });
    await purge();
    expect(await byId(waiting.id)).toMatchObject({ status: 'failed', notice_status: 'none', email: null });
    expect(await byId(failed.id)).toMatchObject({ status: 'failed', last_error: null, email: null });
    expect((await claim()).some((mail) => mail.id === waiting.id)).toBe(false);
  });

  it('depois da retenção, o link antigo não confirma mais', async () => {
    const old = await oldSignup({ days: 100, status: 'sent' });
    expect(await confirm(old.token)).toEqual({ name: 'Pessoa' });
    const other = await oldSignup({ days: 100, status: 'sent' });
    await purge();
    await expect(confirm(other.token)).rejects.toSatisfy(hasCode('FA243'));
  });

  it('a lista mostra o cadastro sem os dados, com a data em que foram removidos', async () => {
    const old = await oldSignup({ days: 200, status: 'sent' });
    await purge();
    const list = await asUser(platform, 'SELECT * FROM app.list_signup_requests(1000)');
    const row = list.find((item) => item.id === old.id);
    expect(row).toMatchObject({ name: null, email: null, whatsapp: null, status: 'sent', cnpj: a.branch1.cnpj });
    expect(row.anonymized_at).not.toBeNull();
  });

  it('os dados removidos não voltam, e não dá para apagar só um deles', async () => {
    const old = await oldSignup({ days: 95 });
    const fresh = await oldSignup({ days: 1 });
    await purge();
    await expect(ownerPool.query("UPDATE signup_request SET anonymized_at = NULL, name = 'Volta', email = 'volta@exemplo.test', whatsapp = '41999990000' WHERE id = $1", [old.id])).rejects.toBeDefined();
    await expect(ownerPool.query('UPDATE signup_request SET anonymized_at = now() WHERE id = $1', [old.id])).rejects.toBeDefined();
    await expect(ownerPool.query('UPDATE signup_request SET email = NULL WHERE id = $1', [fresh.id])).rejects.toBeDefined();
    await expect(ownerPool.query('UPDATE signup_request SET name = NULL, email = NULL, whatsapp = NULL WHERE id = $1', [fresh.id])).rejects.toBeDefined();
    await expect(ownerPool.query('UPDATE signup_request SET anonymized_at = now() WHERE id = $1', [fresh.id])).rejects.toBeDefined();
  });
});

describe('aviso por e-mail ao administrador da plataforma', () => {
  it('só o cadastro que entra na fila de envio pede aviso', async () => {
    const queued = person();
    const unknown = person({ cnpj: branchCnpj(randomRoot()) });
    const noMail = person({ cnpj: a.branchFree.cnpj });
    await signup(queued);
    await signup(unknown);
    await signup(noMail);
    expect((await rowsOf(queued.email))[0].notice_status).toBe('pending');
    expect((await rowsOf(unknown.email))[0].notice_status).toBe('none');
    expect((await rowsOf(noMail.email))[0].notice_status).toBe('none');
  });

  it('só a rotina de e-mail pega e grava os avisos', async () => {
    await expect(asUser(platform, 'SELECT * FROM app.signup_notice_claim(10)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asAnonymous('SELECT app.signup_notice_result($1::uuid[], true, NULL)', [[platform.id]])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.signup_notice_auth_failed($1, $2::uuid[])', [a.branch1.id, [platform.id]])).rejects.toSatisfy(hasCode('FA002'));
  });

  it('sem administrador da plataforma com e-mail, não há aviso e a fila de avisos esvazia', async () => {
    const data = person();
    await signup(data);
    // Os administradores da plataforma valem para o banco todo, e outros arquivos de teste têm os
    // deles: o caso roda numa transação desfeita no fim, para não mexer no que é dos outros.
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await client.query('UPDATE user_account SET email = NULL WHERE id IN (SELECT user_id FROM platform_admin WHERE deleted_at IS NULL)');
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'mail', true)");
      expect((await client.query('SELECT * FROM app.signup_notice_claim(1000)')).rows).toEqual([]);
      const { rows } = await client.query('SELECT notice_status FROM signup_request WHERE email = $1', [data.email]);
      expect(rows).toEqual([{ notice_status: 'none' }]);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
    // Desfeito: o aviso continua na fila.
    expect((await rowsOf(data.email))[0].notice_status).toBe('pending');
  });

  it('junta os cadastros da filial num aviso só, sem os dados de quem se cadastrou', async () => {
    const address = `plataforma${randomInt(1e9)}@suri.test`;
    await ownerPool.query('UPDATE user_account SET email = $2 WHERE id = $1', [platform.id, address]);
    const first = person();
    const second = person();
    await signup(first);
    await signup(second);
    const notices = await noticeClaim();
    const mine = notices.find((notice) => notice.branch_id === a.branch1.id);
    expect(mine).toMatchObject({
      company_name: 'Empresa A', branch_name: 'Filial A 1', cnpj: a.branch1.cnpj,
      from_address: 'loja@farmacia.test', smtp_host: 'smtp.farmacia.test', smtp_port: 587,
    });
    expect(mine.recipients).toContain(address);
    // Um aviso só para a filial, com todos os cadastros que esperavam (estes dois e os anteriores).
    expect(notices.filter((notice) => notice.branch_id === a.branch1.id)).toHaveLength(1);
    expect(mine.total).toBe(mine.ids.length);
    expect(mine.total).toBeGreaterThanOrEqual(2);
    const ids = (await Promise.all([first, second].map((item) => rowsOf(item.email)))).map(([row]) => row.id);
    expect(mine.ids).toEqual(expect.arrayContaining(ids));
    const text = JSON.stringify({ ...mine, encrypted_password: null });
    expect(text).not.toContain(first.email);
    expect(text).not.toContain('Maria');
    expect(text).not.toContain('99999');
    // Já pegos: não saem de novo na mesma hora.
    expect((await noticeClaim()).some((notice) => notice.branch_id === a.branch1.id)).toBe(false);

    await noticeResult(mine.ids, true);
    const [row] = await rowsOf(first.email);
    expect(row.notice_status).toBe('sent');
    expect(row.notice_sent_at).not.toBeNull();
    // O aviso não mexe no envio do link para a pessoa.
    expect(row.status).toBe('pending');
  });

  it('falha: tenta de novo até 5 vezes; senha recusada não gasta a tentativa', async () => {
    const data = person();
    await signup(data);
    const [{ id }] = await rowsOf(data.email);
    const mineIn = async () => (await noticeClaim()).find((notice) => notice.ids.includes(id));

    const refused = await mineIn();
    await asMail('SELECT app.signup_notice_auth_failed($1, $2::uuid[])', [a.branch1.id, refused.ids]);
    expect(await byId(id)).toMatchObject({ notice_status: 'pending', notice_attempts: 0 });
    expect(await mineIn()).toBeUndefined();
    await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = NULL WHERE branch_id = $1', [a.branch1.id]);

    for (let attempt = 1; attempt <= 5; attempt += 1) {
      await ownerPool.query('UPDATE signup_request SET notice_next_attempt_at = now() WHERE id = $1', [id]);
      const mine = await mineIn();
      expect(mine, `tentativa ${attempt}`).toBeDefined();
      await noticeResult(mine.ids, false, ` erro ${attempt} `);
    }
    expect(await byId(id)).toMatchObject({ notice_status: 'failed', notice_attempts: 5, notice_error: 'erro 5', notice_sent_at: null });
  });
});

describe('cadastros novos para cada administrador da plataforma', () => {
  it('conta o que chegou depois da última vez que ele abriu a lista, e a lista marca os novos', async () => {
    await asUser(platform, 'SELECT app.mark_signups_seen()');
    expect(await asUser(platform, 'SELECT app.signup_unseen_count() AS n')).toEqual([{ n: 0 }]);
    const data = person({ cnpj: branchCnpj(randomRoot()) });
    await signup(data);
    expect(await asUser(platform, 'SELECT app.signup_unseen_count() AS n')).toEqual([{ n: 1 }]);
    const list = await asUser(platform, 'SELECT * FROM app.list_signup_requests(1000)');
    expect(list.filter((row) => row.is_new).map((row) => row.email)).toEqual([data.email]);
    await asUser(platform, 'SELECT app.mark_signups_seen()');
    expect(await asUser(platform, 'SELECT app.signup_unseen_count() AS n')).toEqual([{ n: 0 }]);
    expect((await asUser(platform, 'SELECT * FROM app.list_signup_requests(1000)')).some((row) => row.is_new)).toBe(false);
  });

  it('cada administrador tem a sua marca; quem nunca abriu vê todos como novos', async () => {
    const other = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [b.group.id, 'Outra plataforma'])).rows[0];
    await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [other.id]);
    await asUser(platform, 'SELECT app.mark_signups_seen()');
    const [{ n }] = await asUser(other, 'SELECT app.signup_unseen_count() AS n');
    expect(n).toBeGreaterThan(0);
    expect((await asUser(other, 'SELECT * FROM app.list_signup_requests(1000)')).every((row) => row.is_new)).toBe(true);
    expect(await asUser(platform, 'SELECT app.signup_unseen_count() AS n')).toEqual([{ n: 0 }]);
  });

  it('quem não é administrador da plataforma não conta nem marca', async () => {
    await expect(asUser(a.admin, 'SELECT app.signup_unseen_count()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.mark_signups_seen()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asAnonymous('SELECT app.signup_unseen_count()')).rejects.toSatisfy(hasCode('FA002'));
  });
});
