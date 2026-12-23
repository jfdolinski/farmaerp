import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// WhatsApp, entrega 2 parte A (0287): mensagens automáticas ao cliente (nota da venda e avisos do
// crediário), só com o consentimento "whatsapp", no que a filial ligou, sem repetir, e conferidas
// de novo na hora de enviar.

let a;
let b;
let operator;
let product;
let session;
let series;
let instance;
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
const QR = 'https://www.fazenda.pr.gov.br/nfce/qrcode?p=4124&amp;x=1|2|1|ABCDEF';
const XML = `<nfeProc versao="4.00">${'x'.repeat(200)}<infNFeSupl><qrCode><![CDATA[${QR.replace('&amp;', '&')}]]></qrCode><urlChave>www.fazenda.pr.gov.br/nfce/consulta</urlChave></infNFeSupl></nfeProc>`;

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
const asWorker = (sql, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'whatsapp', true)"), sql, params);
const sql = async (text, params) => (await ownerPool.query(text, params)).rows;
async function push(terminal, kind, payload) {
  sequence += 1;
  const rows = await run((c) => setTerminal(c, terminal.id), 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
    { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind, payload },
  ])]);
  return rows[0].r.results[0];
}
async function newSale(customerId, payments = [{ id: uuidV7(), method: 'cash', amount: 1234.5, change: 0 }]) {
  saleNumber += 1;
  const id = uuidV7();
  const result = await push(a.terminal1, 'sale', {
    id, number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: customerId,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, barcode_id: null, quantity: 1, unit_price: 1234.5, discount: 0, total: 1234.5, batch_id: null, release: null }],
    payments, subtotal: 1234.5, discount_total: 0, total: 1234.5,
  });
  expect(result).toMatchObject({ status: 'applied' });
  return id;
}
const nfce = (saleId, overrides = {}) => ({
  id: uuidV7(), sale_id: saleId, series: series.series, number: randomInt(1, 999999), access_key: key(), environment: 2, emission_type: 1,
  status: 'authorized', protocol: String(randomInt(1e9, 9e9)).padEnd(15, '0'), status_code: '100', reason: 'Autorizado o uso da NF-e',
  xml: XML, emitted_at: new Date().toISOString(), authorized_at: new Date().toISOString(), ...overrides,
});
const consent = (customerId, granted) => sql(
  "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'whatsapp', $3, 'store')",
  [a.group.id, customerId, granted],
);
/** Cliente do grupo A, com ou sem telefone e com o consentimento dado, negado ou sem decisão (null). */
async function customer({ phone = `4199${randomInt(1000000, 9999999)}`, granted = true, name = `Maria Teste ${randomInt(1e6)}` } = {}) {
  const [row] = await sql(
    "INSERT INTO customer (economic_group_id, person_type, document, name, phone) VALUES ($1, 'individual', $4, $2, $3) RETURNING id",
    [a.group.id, name, phone, cpf()],
  );
  if (granted !== null) await consent(row.id, granted);
  return row.id;
}
async function authorizedSale(options, docOverrides) {
  const customerId = await customer(options);
  const saleId = await newSale(customerId);
  const doc = nfce(saleId, docOverrides);
  expect(await push(a.terminal1, 'nfce', doc)).toMatchObject({ status: 'applied' });
  return { customerId, saleId, doc };
}
const messagesOf = (customerId) => sql('SELECT * FROM whatsapp_message WHERE customer_id = $1 ORDER BY created_at, id', [customerId]);
const notice = (branch, kind, data, user = a.admin) =>
  asUser(user, 'SELECT app.whatsapp_notice_save($1, $2, $3::jsonb)', [branch.id, kind, JSON.stringify(data)]);
const notices = async (branch, user = a.admin) => (await asUser(user, 'SELECT app.whatsapp_notices($1) AS n', [branch.id]))[0].n;
const connection = (state) => asWorker('SELECT app.whatsapp_connection($1, $2, $3)', [instance, state, '554130001000@s.whatsapp.net']);
const claim = (now = new Date(Date.now() + 60_000)) => asWorker('SELECT * FROM app.whatsapp_claim($1)', [now]);
const creditNotices = async (today) => (await asWorker('SELECT app.whatsapp_credit_notices($1::date) AS r', [today]))[0].r;
const expectCode = async (promise, code) => expect(promise).rejects.toSatisfy(hasCode(code));
const day = (offset) => new Date(Date.now() + offset * 86400000).toISOString().slice(0, 10);
const brDate = (iso) => iso.split('-').reverse().join('/');

/** Cliente com conta de crediário na filial 1 e uma compra parcelada; os vencimentos são acertados à mão. */
async function creditCustomer(dueDates, options) {
  const customerId = await customer(options);
  const accountId = (await asUser(a.admin, 'SELECT app.open_credit_account($1, $2, $3, $4) AS id', [customerId, a.branch1.id, 5000, null]))[0].id;
  const [{ s: schedule }] = await sql(
    `SELECT app.credit_schedule(app.credit_terms(a), app.credit_today(), $2, $3) AS s FROM credit_account a WHERE a.id = $1`,
    [accountId, 1234.5, dueDates.length],
  );
  const saleId = await newSale(customerId, [{ id: uuidV7(), method: 'store_credit', amount: 1234.5, installments: schedule }]);
  await sql('ALTER TABLE credit_installment DISABLE TRIGGER block_immutable_columns');
  try {
    for (const [index, due] of dueDates.entries()) {
      await sql('UPDATE credit_installment SET due_date = $3 WHERE sale_id = $1 AND number = $2', [saleId, index + 1, due]);
    }
  } finally {
    await sql('ALTER TABLE credit_installment ENABLE TRIGGER block_immutable_columns');
  }
  const installments = await sql('SELECT id, number, amount::float AS amount, due_date::text FROM credit_installment WHERE sale_id = $1 ORDER BY number', [saleId]);
  return { customerId, accountId, saleId, installments };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await sql('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name]))[0].id;
  const [user] = await sql('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${randomInt(1e6)}`]);
  await sql('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await sql('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf('OPERADOR DE CAIXA'), a.branch1.id]);
  operator = user;
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto zap ${randomInt(1e6)}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 1234.5, NULL)', [product]);
  session = uuidV7();
  expect((await push(a.terminal1, 'cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 0 })).status).toBe('applied');
  series = (await sql("SELECT * FROM terminal_fiscal_series WHERE terminal_id = $1 AND model = '65' AND deleted_at IS NULL", [a.terminal1.id]))[0];
  instance = (await asUser(a.admin, 'SELECT app.whatsapp_prepare($1) AS n', [a.branch1.id]))[0].n;
  // Envia o dia inteiro, sem intervalo que atrapalhe os testes.
  await asUser(a.admin, 'SELECT app.whatsapp_save($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
    hourlyLimit: 200, dailyLimit: 2000, intervalSeconds: 5, windowStart: '00:00', windowEnd: '23:59' })]);
  // O último minuto do dia também envia: o teste não depende da hora em que roda.
  await ownerPool.query("UPDATE branch_whatsapp SET window_end = '24:00' WHERE branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
  await connection('open');
});
afterAll(closePools);

describe('consentimento de receber mensagens pelo WhatsApp', () => {
  it('aparece entre os consentimentos e é registrado e revogado como os outros', async () => {
    const id = await customer({ granted: null });
    const consents = async () => (await asUser(a.admin, 'SELECT * FROM app.customer_consents($1)', [id])).map((row) => [row.purpose, row.granted]);
    expect(await consents()).toContainEqual(['whatsapp', null]);
    await asUser(a.admin, "SELECT app.record_customer_consent($1, 'whatsapp', true, 'store')", [id]);
    expect(await consents()).toContainEqual(['whatsapp', true]);
    await asUser(a.admin, "SELECT app.record_customer_consent($1, 'whatsapp', false, 'store')", [id]);
    expect(await consents()).toContainEqual(['whatsapp', false]);
  });
});

describe('o que a filial envia sozinha', () => {
  it('nasce tudo desligado, com o texto e os dias padrão', async () => {
    const list = await notices(a.branch2);
    expect(list.map((n) => [n.kind, n.enabled, n.template, n.days])).toEqual([
      ['sale_invoice', false, null, []], ['credit_due', false, null, [3]], ['credit_overdue', false, null, [1, 7]],
    ]);
    expect(list[0].default_template).toContain('{nota}');
    expect(list[1].default_template).toContain('{vencimento}');
  });

  it('grava liga e desliga, texto próprio e dias; texto vazio volta ao padrão', async () => {
    await notice(a.branch2, 'credit_overdue', { enabled: true, template: '  Oi {cliente}, venceu {vencimento}.  ', days: [7, 2, 2, '15'] });
    expect((await notices(a.branch2))[2]).toMatchObject({ enabled: true, template: 'Oi {cliente}, venceu {vencimento}.', days: [2, 7, 15] });
    await notice(a.branch2, 'credit_overdue', { enabled: false, template: ' ', days: [1] });
    expect((await notices(a.branch2))[2]).toMatchObject({ enabled: false, template: null, days: [1] });
    expect(await sql('SELECT count(*)::int AS n FROM branch_whatsapp_notice WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch2.id])).toEqual([{ n: 1 }]);
  });

  it('recusa tipo, liga e desliga, texto e dias inválidos', async () => {
    await expectCode(notice(a.branch1, 'outro', { enabled: true }), 'FA005');
    await expectCode(notice(a.branch1, 'sale_invoice', { enabled: 'sim' }), 'FA005');
    await expectCode(notice(a.branch1, 'sale_invoice', { enabled: true, template: 'x'.repeat(1001) }), 'FA368');
    for (const days of [undefined, [], [1, 2, 3, 4, 5, 6], ['x'], [-1], [31], 'três']) {
      await expectCode(notice(a.branch1, 'credit_due', { enabled: true, days }), 'FA376');
    }
    for (const days of [[0], [91]]) await expectCode(notice(a.branch1, 'credit_overdue', { enabled: true, days }), 'FA376');
    // Vence hoje é aviso válido.
    await notice(a.branch1, 'credit_due', { enabled: false, days: [0, 3] });
    await notice(a.branch1, 'credit_due', { enabled: false, days: [3] });
  });

  it('só quem administra o WhatsApp da filial vê e grava; outro grupo não alcança', async () => {
    await expectCode(notices(a.branch1, a.oneBranchUser), 'FA002');
    await expectCode(notice(a.branch1, 'sale_invoice', { enabled: true }, a.oneBranchUser), 'FA002');
    await expect(notices(a.branch1, b.admin)).rejects.toSatisfy((error) => hasCode('FA006')(error) || hasCode('FA002')(error));
    await expectCode(asUser(a.admin, 'SELECT app.whatsapp_credit_notices()'), 'FA002');
    await expect(asUser(a.admin, "SELECT app.whatsapp_queue($1, 'sale_invoice', $1, '{}'::jsonb, 'x', $1)", [a.branch1.id])).rejects.toThrow(/permission denied/);
  });
});

describe('nota da venda', () => {
  it('desligado na filial: a nota autorizada não gera mensagem', async () => {
    const { customerId } = await authorizedSale();
    expect(await messagesOf(customerId)).toEqual([]);
  });

  it('ligado: o cliente que autorizou recebe o resumo e o endereço da nota, uma vez só', async () => {
    await notice(a.branch1, 'sale_invoice', { enabled: true });
    const { customerId, doc } = await authorizedSale({ name: 'maria aparecida souza' });
    const [message, ...rest] = await messagesOf(customerId);
    expect(rest).toEqual([]);
    expect(message).toMatchObject({
      kind: 'sale_invoice', status: 'pending', branch_id: a.branch1.id, sender_branch_id: a.branch1.id, source_id: doc.id,
      dedupe_key: doc.id, requested_by: null, to_name: 'MARIA APARECIDA SOUZA',
    });
    expect(message.to_phone).toMatch(/^554199\d{7}$/);
    expect(message.body).toMatch(/^Olá, Maria! Obrigado pela compra na .+\. Valor: R\$ 1\.234,50\. Sua nota fiscal: https:\/\/www\.fazenda\.pr\.gov\.br\/nfce\/qrcode\?p=4124&x=1\|2\|1\|ABCDEF$/);
    // A mesma nota chegando de novo do caixa não repete a mensagem.
    await push(a.terminal1, 'nfce', doc);
    expect(await messagesOf(customerId)).toHaveLength(1);
    // Sai na rodada.
    expect((await claim()).map((row) => row.id)).toContain(message.id);
  });

  it('nota sem endereço de consulta leva a chave de acesso; o texto da filial vale', async () => {
    await notice(a.branch1, 'sale_invoice', { enabled: true, template: '{cliente}, nota {nota} de {valor} ({filial}) {outro}' });
    const plain = `<nfeProc versao="4.00">${'x'.repeat(200)}</nfeProc>`;
    const { customerId, doc } = await authorizedSale({ name: 'JOÃO' }, { xml: plain });
    expect((await messagesOf(customerId))[0].body).toMatch(new RegExp(`^João, nota chave de acesso ${doc.access_key} de R\\$ 1\\.234,50 \\(.+\\) \\{outro\\}$`));
    await notice(a.branch1, 'sale_invoice', { enabled: true });
  });

  it('não entra na fila: sem consentimento, consentimento negado, sem telefone, número bloqueado, nota rejeitada, número desconectado', async () => {
    for (const options of [{ granted: null }, { granted: false }, { phone: null }]) {
      expect(await messagesOf((await authorizedSale(options)).customerId)).toEqual([]);
    }
    const blocked = `4198${randomInt(1000000, 9999999)}`;
    await asUser(a.admin, 'SELECT app.whatsapp_block($1, $2)', [blocked, 'Pediu']);
    expect(await messagesOf((await authorizedSale({ phone: blocked })).customerId)).toEqual([]);
    const rejected = await authorizedSale({}, { status: 'rejected', protocol: null, authorized_at: null, status_code: '539', reason: 'Rejeição' });
    expect(await messagesOf(rejected.customerId)).toEqual([]);
    await connection('close');
    try {
      expect(await messagesOf((await authorizedSale()).customerId)).toEqual([]);
    } finally {
      await connection('open');
    }
  });

  it('na hora de enviar: consentimento retirado, nota cancelada e mensagem velha não saem', async () => {
    const revoked = await authorizedSale();
    const canceled = await authorizedSale();
    const good = await authorizedSale();
    await consent(revoked.customerId, false);
    await sql("UPDATE fiscal_document SET status = 'canceled' WHERE id = $1", [canceled.doc.id]);
    await claim();
    expect((await messagesOf(revoked.customerId))[0]).toMatchObject({ status: 'canceled', last_error: 'O cliente retirou a autorização' });
    expect((await messagesOf(canceled.customerId))[0]).toMatchObject({ status: 'canceled', last_error: 'A nota foi cancelada' });
    expect((await messagesOf(good.customerId))[0].status).toBe('pending');
    // Dois dias parada na fila (número desconectado, limite do dia): não sai mais.
    await claim(new Date(Date.now() + 3 * 86400000));
    expect((await messagesOf(good.customerId))[0]).toMatchObject({ status: 'canceled', last_error: 'Passou do prazo de envio' });
  });

  it('vai para o telefone marcado como WhatsApp no cadastro; sem nenhum marcado, para o principal', async () => {
    const customerId = await customer({ phone: '4133330000' });
    const phone = (number, whatsapp, primary) => sql(
      "INSERT INTO customer_phone (economic_group_id, customer_id, label, number, whatsapp, is_primary) VALUES ($1, $2, 'mobile', $3, $4, $5)",
      [a.group.id, customerId, number, whatsapp, primary]);
    const target = async () => (await sql('SELECT app.whatsapp_customer_phone($1) AS p', [customerId]))[0].p;
    expect(await target()).toBe('554133330000');
    await phone('41911112222', false, false);
    expect(await target()).toBe('554133330000');
    await phone('41933334444', true, false);
    expect(await target()).toBe('5541933334444');
    const saleId = await newSale(customerId);
    expect(await push(a.terminal1, 'nfce', nfce(saleId))).toMatchObject({ status: 'applied' });
    expect((await messagesOf(customerId))[0].to_phone).toBe('5541933334444');
  });

  it('a filial que usa o número de outra envia por ele', async () => {
    await asUser(a.admin, 'SELECT app.whatsapp_prepare($1)', [a.branch2.id]);
    await asUser(a.admin, 'SELECT app.whatsapp_save($1, $2::jsonb)', [a.branch2.id, JSON.stringify({
      usesBranchId: a.branch1.id, hourlyLimit: 30, dailyLimit: 200, intervalSeconds: 30, windowStart: '08:00', windowEnd: '20:00' })]);
    await notice(a.branch2, 'sale_invoice', { enabled: true });
    const customerId = await customer();
    const source = uuidV7();
    const [{ id }] = await sql("SELECT app.whatsapp_queue($1, 'sale_invoice', $2, $3::jsonb, $4, $5) AS id",
      [a.branch2.id, customerId, JSON.stringify({ valor: 'R$ 1,00', nota: 'x' }), source, source]);
    expect((await messagesOf(customerId))[0]).toMatchObject({ id, branch_id: a.branch2.id, sender_branch_id: a.branch1.id });
    // A mesma origem não entra duas vezes.
    expect(await sql("SELECT app.whatsapp_queue($1, 'sale_invoice', $2, '{}'::jsonb, $3, $4) AS id", [a.branch2.id, customerId, source, source])).toEqual([{ id: null }]);
  });
});

describe('aviso no caixa de que a nota vai por WhatsApp', () => {
  const pull = async (terminal, type) => {
    const rows = await run((c) => setTerminal(c, terminal.id), 'SELECT app.pdv_pull(NULL, NULL, NULL, 500) AS r');
    return rows[0].r.items.filter((item) => item.type === type);
  };
  const branchSends = async (terminal) => (await pull(terminal, 'fiscal'))[0].data.sale_whatsapp;
  const phoneEnd = async (id) =>
    (await sql('SELECT d.data FROM app.pdv_customer_data($1, ARRAY[$2::uuid]) d', [a.terminal1.id, id]))[0].data.whatsapp_phone_end;
  const xidOf = async (entity, id) =>
    (await sql('SELECT xid::text AS x FROM sync_change WHERE entity = $1 AND entity_id = $2 AND deleted_at IS NULL', [entity, id]))[0]?.x ?? null;
  /** Roda a ação e diz se ela fez o item descer de novo. */
  const marks = async (entity, id, action) => {
    const before = await xidOf(entity, id);
    await action();
    return (await xidOf(entity, id)) !== before;
  };
  const cached = async (options) => {
    const id = await customer(options);
    await sql('INSERT INTO pdv_customer_cache (economic_group_id, terminal_id, customer_id) VALUES ($1, $2, $3)', [a.group.id, a.terminal1.id, id]);
    return id;
  };

  it('a filial diz que envia só com a mensagem ligada e o número conectado, e desce de novo quando isso muda', async () => {
    const changed = (action) => marks('fiscal', a.branch1.id, action);
    await notice(a.branch1, 'sale_invoice', { enabled: false });
    expect(await branchSends(a.terminal1)).toBe(false);
    expect(await changed(() => notice(a.branch1, 'sale_invoice', { enabled: true }))).toBe(true);
    expect(await branchSends(a.terminal1)).toBe(true);
    // Só o texto mudou, outro tipo de mensagem ou a conferência da conexão: nada desce.
    expect(await changed(() => notice(a.branch1, 'sale_invoice', { enabled: true, template: 'Nota {nota}' }))).toBe(false);
    expect(await changed(() => notice(a.branch1, 'credit_due', { enabled: false, days: [3] }))).toBe(false);
    expect(await changed(() => connection('open'))).toBe(false);
    await notice(a.branch1, 'sale_invoice', { enabled: true });
    // O número caiu: nada entra na fila, então nada de aviso.
    expect(await changed(() => connection('close'))).toBe(true);
    expect(await branchSends(a.terminal1)).toBe(false);
    expect(await changed(() => connection('open'))).toBe(true);
    expect(await branchSends(a.terminal1)).toBe(true);
  });

  it('a filial que usa o número de outra segue a conexão dela', async () => {
    const changed = (action) => marks('fiscal', a.branch2.id, action);
    const uses = (branchId) => asUser(a.admin, 'SELECT app.whatsapp_save($1, $2::jsonb)', [a.branch2.id, JSON.stringify({
      usesBranchId: branchId, hourlyLimit: 30, dailyLimit: 200, intervalSeconds: 30, windowStart: '08:00', windowEnd: '20:00' })]);
    await notice(a.branch2, 'sale_invoice', { enabled: true });
    // Com número próprio ainda sem conectar, não envia.
    await uses('');
    expect(await branchSends(a.terminal2)).toBe(false);
    expect(await changed(() => uses(a.branch1.id))).toBe(true);
    expect(await branchSends(a.terminal2)).toBe(true);
    expect(await changed(() => connection('close'))).toBe(true);
    expect(await branchSends(a.terminal2)).toBe(false);
    await connection('open');
    await notice(a.branch2, 'sale_invoice', { enabled: false });
  });

  it('o cliente desce só com o final do telefone, se autorizou, tem telefone e aceita receber', async () => {
    const phone = `4197${randomInt(1000000, 9999999)}`;
    const id = await cached({ phone, granted: null });
    const changed = (action) => marks('customer', id, action);
    expect(await phoneEnd(id)).toBeNull();
    expect(await changed(() => consent(id, true))).toBe(true);
    expect(await phoneEnd(id)).toBe(phone.slice(-4));
    expect(await phoneEnd(await cached({ phone: null }))).toBeNull();
    // Pediu para não receber: sem aviso; saiu da lista: volta.
    let blockedId;
    expect(await changed(async () => {
      blockedId = (await asUser(a.admin, 'SELECT app.whatsapp_block($1, $2) AS id', [phone, 'Pediu']))[0].id;
    })).toBe(true);
    expect(await phoneEnd(id)).toBeNull();
    expect(await changed(() => asUser(a.admin, 'SELECT app.whatsapp_unblock($1)', [blockedId]))).toBe(true);
    expect(await phoneEnd(id)).toBe(phone.slice(-4));
    expect(await changed(() => consent(id, false))).toBe(true);
    expect(await phoneEnd(id)).toBeNull();
  });

  it('o aviso e a fila concordam: quem recebe o aviso recebe a mensagem, e vice-versa', async () => {
    await notice(a.branch1, 'sale_invoice', { enabled: true });
    for (const options of [{}, { granted: false }, { phone: null }, { phone: '0000000000' }]) {
      const { customerId } = await authorizedSale(options);
      await sql('INSERT INTO pdv_customer_cache (economic_group_id, terminal_id, customer_id) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING', [a.group.id, a.terminal1.id, customerId]);
      const told = (await branchSends(a.terminal1)) && (await phoneEnd(customerId)) !== null;
      expect(told).toBe((await messagesOf(customerId)).length === 1);
    }
  });
});

describe('avisos do crediário', () => {
  it('avisa nos dias escolhidos, uma vez por vencimento, somando as parcelas do dia', async () => {
    await notice(a.branch1, 'credit_due', { enabled: true, days: [3] });
    await notice(a.branch1, 'credit_overdue', { enabled: true, days: [1, 7] });
    // Duas parcelas vencendo daqui a 3 dias (uma mensagem só), uma daqui a 10 (sem aviso hoje).
    const due = await creditCustomer([day(3), day(3), day(10)]);
    const late = await creditCustomer([day(-1), day(-7), day(-3)]);
    const result = await creditNotices(day(0));
    expect(result.changed).toBeGreaterThanOrEqual(3);

    const dueMessages = await messagesOf(due.customerId);
    expect(dueMessages).toHaveLength(1);
    const total = due.installments.slice(0, 2).reduce((sum, i) => sum + i.amount, 0);
    const money = `R$ ${total.toFixed(2).replace('.', ',').replace(/\B(?=(\d{3})+(?!\d))/g, '.')}`;
    expect(dueMessages[0]).toMatchObject({ kind: 'credit_due', status: 'pending', source_id: due.accountId, dedupe_key: `${due.accountId}:${day(3)}:3` });
    expect(dueMessages[0].body).toBe(
      `Olá, Maria! Lembrete da ${dueMessages[0].body.match(/Lembrete da (.+): seu/)[1]}: seu crediário de ${money} vence em ${brDate(day(3))}. Se já pagou, desconsidere este aviso.`,
    );

    const lateMessages = await messagesOf(late.customerId);
    expect(lateMessages.map((m) => [m.kind, m.dedupe_key]).sort()).toEqual([
      ['credit_overdue', `${late.accountId}:${day(-1)}:1`], ['credit_overdue', `${late.accountId}:${day(-7)}:7`],
    ].sort());
    expect(lateMessages[0].body).toMatch(/venceu em \d{2}\/\d{2}\/\d{4}\. Passe na loja/);

    // Rodar de novo no mesmo dia não repete.
    expect((await creditNotices(day(0))).changed).toBe(0);
    expect(await messagesOf(due.customerId)).toHaveLength(1);
    expect(await messagesOf(late.customerId)).toHaveLength(2);
  });

  it('parcela paga não avisa; paga depois de entrar na fila, a mensagem é cancelada', async () => {
    const paid = await creditCustomer([day(3)]);
    const later = await creditCustomer([day(3)]);
    const pay = async (target) => {
      const [installment] = target.installments;
      expect(await push(a.terminal1, 'credit_payment', {
        id: uuidV7(), cash_session_id: session, customer_id: target.customerId, received_by: operator.id,
        received_at: new Date().toISOString(), method: 'cash', amount: installment.amount,
      })).toMatchObject({ status: 'applied' });
    };
    await pay(paid);
    await creditNotices(day(0));
    expect(await messagesOf(paid.customerId)).toEqual([]);
    expect(await messagesOf(later.customerId)).toHaveLength(1);
    await pay(later);
    await claim();
    expect((await messagesOf(later.customerId))[0]).toMatchObject({ status: 'canceled', last_error: 'O crediário já foi pago' });
  });

  it('sem consentimento ou com o aviso desligado, nada entra', async () => {
    const silent = await creditCustomer([day(3)], { granted: null });
    await creditNotices(day(0));
    expect(await messagesOf(silent.customerId)).toEqual([]);
    await notice(a.branch1, 'credit_due', { enabled: false, days: [3] });
    const off = await creditCustomer([day(3)]);
    await creditNotices(day(0));
    expect(await messagesOf(off.customerId)).toEqual([]);
  });
});
