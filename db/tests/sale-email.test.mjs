import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// E-mail da filial (parte 4a): a compra vai ao cliente por e-mail, só com o consentimento
// "purchase_email", pela conta da filial com o envio ligado. Fila, conferência na hora de enviar,
// resultado, pausa por senha recusada e reenvio pela tela da venda.

let a;
let b;
let operator;
let product;
let session;
let series;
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
/** CPF gerado na hora para o teste (válido no dígito, de ninguém). */
function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const total = digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0);
    const rest = (total * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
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
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asMail = (sql, params) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'mail', true)"), sql, params);
async function push(terminal, kind, payload) {
  sequence += 1;
  const rows = await run((c) => setTerminal(c, terminal.id), 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
    { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind, payload },
  ])]);
  return rows[0].r.results[0];
}
async function newSale(customerId) {
  saleNumber += 1;
  const id = uuidV7();
  const result = await push(a.terminal1, 'sale', {
    id, number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: customerId,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, barcode_id: null, quantity: 1, unit_price: 10, discount: 0, total: 10, batch_id: null, release: null }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 10, change: 0 }], subtotal: 10, discount_total: 0, total: 10,
  });
  expect(result.status).toBe('applied');
  return id;
}
const nfce = (saleId, overrides = {}) => ({
  id: uuidV7(), sale_id: saleId, series: series.series, number: randomInt(1, 999999), access_key: key(), environment: 2, emission_type: 1,
  status: 'authorized', protocol: String(randomInt(1e9, 9e9)).padEnd(15, '0'), status_code: '100', reason: 'Autorizado o uso da NF-e',
  xml: XML, emitted_at: new Date().toISOString(), authorized_at: new Date().toISOString(), ...overrides,
});
/** Cliente do grupo A, com ou sem e-mail e com o consentimento dado ou não. */
async function customer({ email = `cli${randomInt(1e9)}@cliente.test`, consent = true } = {}) {
  const { rows: [row] } = await ownerPool.query(
    "INSERT INTO customer (economic_group_id, person_type, document, name, email) VALUES ($1, 'individual', $4, $2, $3) RETURNING id",
    [a.group.id, `Maria Teste ${randomInt(1e6)}`, email, cpf()],
  );
  if (consent !== null) {
    await ownerPool.query(
      "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'purchase_email', $3, 'store')",
      [a.group.id, row.id, consent],
    );
  }
  return row.id;
}
const emailsOf = (saleId) => ownerPool.query('SELECT * FROM sale_email WHERE sale_id = $1 ORDER BY created_at, id', [saleId]).then((r) => r.rows);
/** Venda com nota autorizada de um cliente novo. */
async function authorizedSale(options) {
  const customerId = await customer(options);
  const saleId = await newSale(customerId);
  const doc = nfce(saleId);
  expect(await push(a.terminal1, 'nfce', doc)).toMatchObject({ status: 'applied' });
  return { customerId, saleId, doc };
}
const setSending = (branch, on) => ownerPool.query('UPDATE branch_mail_account SET send_purchases = $2 WHERE branch_id = $1 AND deleted_at IS NULL', [branch.id, on]);
const claimAll = () => asMail('SELECT * FROM app.sale_email_claim(100)');
const expectCode = async (promise, code) => expect(promise).rejects.toSatisfy(hasCode(code));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const { rows: [user] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${randomInt(1e6)}`]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf('OPERADOR DE CAIXA'), a.branch1.id]);
  operator = user;
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto e-mail ${randomInt(1e6)}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [product]);
  session = uuidV7();
  expect((await push(a.terminal1, 'cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 0 })).status).toBe('applied');
  series = (await ownerPool.query("SELECT * FROM terminal_fiscal_series WHERE terminal_id = $1 AND model = '65' AND deleted_at IS NULL", [a.terminal1.id])).rows[0];
  await ownerPool.query(
    `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                      encrypted_password, password_set_at, send_purchases)
     VALUES ($1, $2, 'loja@farmacia.test', 'smtp.farmacia.test', 587, 'imap.farmacia.test', 993, $3, now(), true)`,
    [a.group.id, a.branch1.id, Buffer.alloc(40, 4)],
  );
});
afterAll(closePools);

describe('consentimento de receber as compras por e-mail', () => {
  it('aparece entre os consentimentos e é registrado e revogado como os outros', async () => {
    const id = await customer({ consent: null });
    const consents = async () => (await asUser(a.admin, 'SELECT * FROM app.customer_consents($1)', [id])).map((row) => [row.purpose, row.granted]);
    expect(await consents()).toEqual([['marketing', null], ['facial_recognition', null], ['cashback', null], ['purchase_email', null], ['whatsapp', null]]);
    await asUser(a.admin, "SELECT app.record_customer_consent($1, 'purchase_email', true, 'store')", [id]);
    expect((await consents())[3]).toEqual(['purchase_email', true]);
    await asUser(a.admin, "SELECT app.record_customer_consent($1, 'purchase_email', false, 'phone')", [id]);
    expect((await consents())[3]).toEqual(['purchase_email', false]);
    await expect(ownerPool.query(
      "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'sms', true, 'store')",
      [a.group.id, id],
    )).rejects.toMatchObject({ constraint: 'customer_consent_event_purpose_check' });
  });

  it('o endereço aparece mascarado', async () => {
    const mask = async (value) => (await ownerPool.query('SELECT app.mask_email($1) AS m', [value])).rows[0].m;
    expect(await mask('joana.silva@gmail.com')).toBe('j***@gmail.com');
    expect(await mask('x@a.com')).toBe('x***@a.com');
    expect(await mask(null)).toBeNull();
    expect(await mask('@sem.com')).toBeNull();
    expect(await mask('semarroba')).toBeNull();
  });
});

describe('fila do envio', () => {
  it('nota autorizada de cliente com e-mail e consentimento, na filial com o envio ligado, entra uma vez', async () => {
    const { saleId, doc, customerId } = await authorizedSale();
    const [queued] = await emailsOf(saleId);
    expect(queued).toMatchObject({
      kind: 'auto', status: 'pending', attempts: 0, fiscal_document_id: doc.id, customer_id: customerId, branch_id: a.branch1.id, requested_by: null,
    });
    // A mesma nota de novo não duplica.
    expect(await push(a.terminal1, 'nfce', doc)).toMatchObject({ status: 'applied' });
    expect(await emailsOf(saleId)).toHaveLength(1);
  });

  it('sem consentimento, consentimento revogado, sem e-mail, sem cliente ou com o envio desligado, não entra', async () => {
    for (const options of [{ consent: null }, { consent: false }, { email: null }]) {
      const { saleId } = await authorizedSale(options);
      expect(await emailsOf(saleId), JSON.stringify(options)).toEqual([]);
    }
    const anonymous = await newSale(null);
    await push(a.terminal1, 'nfce', nfce(anonymous));
    expect(await emailsOf(anonymous)).toEqual([]);
    // Outro consentimento (marketing) dado depois não vale para o e-mail das compras.
    const other = await customer({ consent: false });
    await ownerPool.query("INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'marketing', true, 'store')", [a.group.id, other]);
    const otherSale = await newSale(other);
    await push(a.terminal1, 'nfce', nfce(otherSale));
    expect(await emailsOf(otherSale)).toEqual([]);
    await setSending(a.branch1, false);
    try {
      const { saleId } = await authorizedSale();
      expect(await emailsOf(saleId)).toEqual([]);
    } finally {
      await setSending(a.branch1, true);
    }
  });

  it('nota pendente só entra quando é autorizada; rejeitada não entra', async () => {
    const customerId = await customer();
    const saleId = await newSale(customerId);
    const pending = nfce(saleId, { status: 'pending', protocol: null, authorized_at: null, status_code: null, reason: 'Sefaz não respondeu' });
    await push(a.terminal1, 'nfce', pending);
    expect(await emailsOf(saleId)).toEqual([]);
    await push(a.terminal1, 'nfce', { ...pending, status: 'authorized', protocol: '135260000000001', status_code: '100', authorized_at: new Date().toISOString() });
    expect(await emailsOf(saleId)).toHaveLength(1);

    const rejectedSale = await newSale(await customer());
    await push(a.terminal1, 'nfce', nfce(rejectedSale, { status: 'rejected', protocol: null, authorized_at: null, status_code: '539', reason: 'Duplicidade' }));
    expect(await emailsOf(rejectedSale)).toEqual([]);
  });
});

describe('rotina de envio', () => {
  it('só a rotina de e-mail pega e registra; vem o endereço, o assunto, o texto, a nota e a conta da filial', async () => {
    const { saleId, doc } = await authorizedSale({ email: 'joana.cliente@gmail.com' });
    const [queued] = await emailsOf(saleId);
    await expectCode(asUser(a.admin, 'SELECT * FROM app.sale_email_claim(10)'), 'FA002');
    await expectCode(asUser(a.admin, 'SELECT app.sale_email_result($1, true, NULL)', [queued.id]), 'FA002');
    const mine = (await claimAll()).find((row) => row.id === queued.id);
    expect(mine).toMatchObject({
      branch_id: a.branch1.id, to_address: 'joana.cliente@gmail.com', model: '65', access_key: doc.access_key, xml: XML,
      from_address: 'loja@farmacia.test', smtp_host: 'smtp.farmacia.test', smtp_port: 587, encrypted_password: Buffer.alloc(40, 4),
    });
    expect(mine.subject).toMatch(/^Sua compra na .+ - NFC-e nº \d+$/);
    expect(mine.body).toMatch(/^Olá, MARIA\./);
    expect(mine.body).toContain(`Chave de acesso: ${doc.access_key}`);
    expect(mine.body).toContain('Para não receber mais, é só pedir na loja.');
    // Pego: não sai de novo antes da hora.
    expect((await claimAll()).some((row) => row.id === queued.id)).toBe(false);
    expect((await asMail('SELECT app.sale_email_result($1, true, NULL) AS s', [queued.id]))[0].s).toBe('sent');
    expect((await emailsOf(saleId))[0]).toMatchObject({ status: 'sent', sent_to: 'j***@gmail.com', attempts: 1, last_error: null, sent_at: expect.any(Date) });
    // Depois de enviado, outro resultado não muda nada.
    expect((await asMail('SELECT app.sale_email_result($1, false, $2) AS s', [queued.id, 'x']))[0].s).toBe('sent');
    await expectCode(asMail('SELECT app.sale_email_result($1, true, NULL)', [a.branch1.id]), 'FA006');
  });

  it('falha tenta de novo, com espera crescente, e para depois de 10 tentativas', async () => {
    const { saleId } = await authorizedSale();
    const [queued] = await emailsOf(saleId);
    await claimAll();
    expect((await asMail('SELECT app.sale_email_result($1, false, $2) AS s', [queued.id, '  Servidor recusou  ']))[0].s).toBe('pending');
    const waiting = (await emailsOf(saleId))[0];
    expect(waiting).toMatchObject({ status: 'pending', last_error: 'Servidor recusou', attempts: 1 });
    expect(waiting.next_attempt_at.getTime() - Date.now()).toBeGreaterThan(9 * 60_000);
    await ownerPool.query('UPDATE sale_email SET attempts = 10 WHERE id = $1', [queued.id]);
    expect((await asMail('SELECT app.sale_email_result($1, false, NULL) AS s', [queued.id]))[0].s).toBe('failed');
    expect((await emailsOf(saleId))[0]).toMatchObject({ status: 'failed', last_error: null });
  });

  it('na hora de enviar, nota cancelada, consentimento revogado ou e-mail apagado não saem', async () => {
    const canceled = await authorizedSale();
    await ownerPool.query("UPDATE fiscal_document SET status = 'canceled' WHERE id = $1", [canceled.doc.id]);
    const revoked = await authorizedSale();
    await ownerPool.query(
      "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'purchase_email', false, 'store')",
      [a.group.id, revoked.customerId],
    );
    const erased = await authorizedSale();
    await ownerPool.query('UPDATE customer SET email = NULL WHERE id = $1', [erased.customerId]);
    const claimed = (await claimAll()).map((row) => row.id);
    for (const [sale, reason] of [[canceled, 'canceled'], [revoked, 'no_consent'], [erased, 'no_email']]) {
      const [row] = await emailsOf(sale.saleId);
      expect(claimed, reason).not.toContain(row.id);
      expect(row, reason).toMatchObject({ status: 'skipped', skip_reason: reason, attempts: 0 });
    }
  });

  it('envio desligado ou conta parada por senha recusada: espera; a senha recusada não gasta tentativa', async () => {
    const { saleId } = await authorizedSale();
    const [queued] = await emailsOf(saleId);
    await setSending(a.branch1, false);
    try {
      expect((await claimAll()).some((row) => row.id === queued.id)).toBe(false);
    } finally {
      await setSending(a.branch1, true);
    }
    expect((await emailsOf(saleId))[0].status).toBe('pending');
    expect((await claimAll()).some((row) => row.id === queued.id)).toBe(true);
    await asMail('SELECT app.mail_auth_failed($1, $2)', [a.branch1.id, queued.id]);
    const restored = (await emailsOf(saleId))[0];
    expect(restored).toMatchObject({ status: 'pending', attempts: 0, last_error: 'O servidor de e-mail da filial recusou o usuário ou a senha' });
    expect(restored.next_attempt_at.getTime()).toBeLessThanOrEqual(Date.now() + 1000);
    try {
      expect((await claimAll()).some((row) => row.id === queued.id)).toBe(false);
      // Senha nova solta a conta e o envio sai.
      await ownerPool.query('UPDATE branch_mail_account SET encrypted_password = $2 WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id, Buffer.alloc(40, 4)]);
      await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = NULL WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
      expect((await claimAll()).some((row) => row.id === queued.id)).toBe(true);
    } finally {
      await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = NULL, inbox_last_code = NULL WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
    }
    // Já enviado não ganha tentativa de volta.
    await asMail('SELECT app.sale_email_result($1, true, NULL)', [queued.id]);
    await asMail('SELECT app.mail_auth_failed($1, $2)', [a.branch1.id, queued.id]);
    expect((await emailsOf(saleId))[0]).toMatchObject({ status: 'sent', attempts: 1 });
    await ownerPool.query('UPDATE branch_mail_account SET auth_failed_at = NULL, inbox_last_code = NULL WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
  });
});

describe('tela da venda e reenvio', () => {
  it('mostra os envios com o endereço mascarado; reenvia com permissão; um reenvio na fila basta', async () => {
    const { saleId } = await authorizedSale({ email: 'pedro@exemplo.test' });
    const [auto] = await emailsOf(saleId);
    await claimAll();
    await asMail('SELECT app.sale_email_result($1, true, NULL)', [auto.id]);
    const view = async (user = a.admin) => (await asUser(user, 'SELECT app.sale_emails($1) AS v', [saleId]))[0].v;
    expect(await view()).toMatchObject({
      can_resend: true, consent: true, address: 'p***@exemplo.test', enabled: true,
      emails: [{ kind: 'auto', status: 'sent', sent_to: 'p***@exemplo.test', attempts: 1, requested_by_name: null }],
    });
    expect(JSON.stringify(await view())).not.toContain('pedro@');
    const id = (await asUser(a.admin, 'SELECT app.resend_sale_email($1) AS id', [saleId]))[0].id;
    expect((await asUser(a.admin, 'SELECT app.resend_sale_email($1) AS id', [saleId]))[0].id).toBe(id);
    const rows = await emailsOf(saleId);
    expect(rows).toHaveLength(2);
    expect(rows[1]).toMatchObject({ id, kind: 'manual', status: 'pending', requested_by: a.admin.id });
    expect((await view()).emails[0]).toMatchObject({ kind: 'manual', status: 'pending', requested_by_name: a.admin.name });
    // Quem não tem a permissão não reenvia nem vê; outro grupo não acha a venda.
    await expectCode(asUser(a.oneBranchUser, 'SELECT app.resend_sale_email($1)', [saleId]), 'FA002');
    expect(await view(a.oneBranchUser)).toBeNull();
    await expectCode(asUser(b.admin, 'SELECT app.resend_sale_email($1)', [saleId]), 'FA006');
    expect(await view(b.admin)).toBeNull();
  });

  it('reenvio pede nota autorizada, cliente com consentimento e e-mail, e o envio ligado', async () => {
    const noNote = await newSale(await customer());
    await expectCode(asUser(a.admin, 'SELECT app.resend_sale_email($1)', [noNote]), 'FA653');
    const pendingNote = await newSale(await customer());
    await push(a.terminal1, 'nfce', nfce(pendingNote, { status: 'pending', protocol: null, authorized_at: null, status_code: null, reason: 'Sefaz não respondeu' }));
    await expectCode(asUser(a.admin, 'SELECT app.resend_sale_email($1)', [pendingNote]), 'FA653');
    const anonymous = await newSale(null);
    await push(a.terminal1, 'nfce', nfce(anonymous));
    await expectCode(asUser(a.admin, 'SELECT app.resend_sale_email($1)', [anonymous]), 'FA654');
    const noConsent = await authorizedSale({ consent: false });
    await expectCode(asUser(a.admin, 'SELECT app.resend_sale_email($1)', [noConsent.saleId]), 'FA654');
    const noEmail = await authorizedSale({ email: null });
    await expectCode(asUser(a.admin, 'SELECT app.resend_sale_email($1)', [noEmail.saleId]), 'FA655');
    const ok = await authorizedSale();
    await claimAll();
    await setSending(a.branch1, false);
    try {
      await expectCode(asUser(a.admin, 'SELECT app.resend_sale_email($1)', [ok.saleId]), 'FA656');
      expect((await asUser(a.admin, 'SELECT app.sale_emails($1) AS v', [ok.saleId]))[0].v).toMatchObject({ enabled: false });
    } finally {
      await setSending(a.branch1, true);
    }
  });

  it('as regras de cada coluna barram dado inválido e o que identifica o envio não muda', async () => {
    const { saleId } = await authorizedSale();
    const [row] = await emailsOf(saleId);
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const fails = async (sql, constraint, params = [row.id]) => {
        await client.query('SAVEPOINT s');
        await expect(client.query(sql, params)).rejects.toMatchObject({ constraint });
        await client.query('ROLLBACK TO s');
      };
      await fails("UPDATE sale_email SET status = 'other' WHERE id = $1", 'sale_email_status_check');
      await fails("UPDATE sale_email SET status = 'skipped', skip_reason = 'other' WHERE id = $1", 'sale_email_skip_reason_check');
      await fails("UPDATE sale_email SET status = 'skipped' WHERE id = $1", 'sale_email_skipped_check');
      await fails("UPDATE sale_email SET skip_reason = 'no_email' WHERE id = $1", 'sale_email_skipped_check');
      await fails("UPDATE sale_email SET status = 'sent' WHERE id = $1", 'sale_email_sent_check');
      await fails('UPDATE sale_email SET attempts = 101 WHERE id = $1', 'sale_email_attempts_check');
      await fails('UPDATE sale_email SET last_error = repeat($2, 301) WHERE id = $1', 'sale_email_error_check', [row.id, 'x']);
      await fails('UPDATE sale_email SET sent_to = repeat($2, 255) WHERE id = $1', 'sale_email_sent_to_check', [row.id, 'x']);
      const insert = (kind, requestedBy) => client.query(
        `INSERT INTO sale_email (economic_group_id, branch_id, sale_id, fiscal_document_id, customer_id, kind, requested_by)
         SELECT economic_group_id, branch_id, sale_id, fiscal_document_id, customer_id, $2, $3 FROM sale_email WHERE id = $1`,
        [row.id, kind, requestedBy],
      );
      for (const [kind, requestedBy, constraint] of [
        ['auto', null, 'sale_email_auto_key'], ['other', null, 'sale_email_kind_check'],
        ['manual', null, 'sale_email_manual_check'], ['auto', a.admin.id, 'sale_email_manual_check'],
      ]) {
        await client.query('SAVEPOINT s');
        await expect(insert(kind, requestedBy)).rejects.toMatchObject({ constraint });
        await client.query('ROLLBACK TO s');
      }
      await client.query('SAVEPOINT s');
      await expect(client.query("UPDATE sale_email SET kind = 'manual', requested_by = $2 WHERE id = $1", [row.id, a.admin.id]))
        .rejects.toSatisfy(hasCode('FA104'));
      await client.query('ROLLBACK TO s');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
