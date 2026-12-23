import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser } from './helpers.mjs';

// WhatsApp, entrega 2 parte B (0290): pedido de compra e pedido de carta de correção ao fornecedor,
// com o PDF anexado (a fila guarda o tipo do anexo; o texto do PDF sai de app.whatsapp_attachment).

let a;
let b;
let buyer;
let instance;
let supplierId;
let emitter;
const tag = () => randomBytes(4).toString('hex');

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
const expectCode = (promise, code) => expect(promise).rejects.toSatisfy(hasCode(code));

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey(cnpj, number) {
  const base = `352611${cnpj}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
async function product(name) {
  const code = gtin();
  const id = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `${name} ${tag()}`, barcode: code })]))[0].id;
  return { id, code };
}
async function userWith(name, permissions, branch) {
  const [role] = await sql('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`]);
  await sql('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, permissions]);
  const [user] = await sql('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, name]);
  await sql('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await sql('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch.id]);
  return user;
}
const order = async (items, user = a.admin) =>
  (await asUser(user, 'SELECT app.create_purchase_order($1, $2, $3::jsonb) AS id', [a.branch1.id, supplierId, JSON.stringify(items)]))[0].id;
const sendOrder = async (id, user = a.admin) => (await asUser(user, 'SELECT app.whatsapp_send_purchase_order($1) AS id', [id]))[0].id;
const sendCorrection = async (invoiceId, user = a.admin) => (await asUser(user, 'SELECT app.whatsapp_send_correction($1) AS id', [invoiceId]))[0].id;
const message = async (id) => (await sql('SELECT * FROM whatsapp_message WHERE id = $1', [id]))[0];
const claim = (now = new Date(Date.now() + 60_000)) => asWorker('SELECT * FROM app.whatsapp_claim($1)', [now]);
const attachment = async (id) => (await asWorker('SELECT * FROM app.whatsapp_attachment($1)', [id]))[0];
const settle = () => sql("UPDATE whatsapp_message SET status = 'canceled', last_attempt_at = NULL WHERE sender_branch_id = $1 AND status = 'pending'", [a.branch1.id]);

/** Nota de compra importada do fornecedor, com uma pendência de carta de correção de lote aberta. */
async function correction() {
  const prod = await product('Item da nota');
  const number = randomInt(1, 999_999_999);
  const issued = new Date(Date.now() - 2 * 86400000).toISOString();
  const xml = `<nfeProc>${tag()}</nfeProc>`;
  const data = {
    accessKey: accessKey(emitter.cnpj, number), series: 1, number, issuedAt: issued, operationType: 1, purpose: 1, environment: 2,
    protocolNumber: '135260000000001', authorizedAt: issued, destCnpj: a.branch1.cnpj,
    emitter: { cnpj: emitter.cnpj, legalName: emitter.name, state: 'SP' },
    totals: { products: '40.00', invoice: '40.00' },
    items: [{ number: 1, supplierCode: `C-${prod.code}`, barcode: prod.code, description: 'ITEM DE TESTE', ncm: '30049099', cfop: '6102', unit: 'CX',
      quantity: '10.0000', unitPrice: '4', productsValue: '40.00', batches: [] }],
  };
  const invoiceId = (await asUser(a.admin, 'SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), xml, createHash('sha256').update(xml).digest('hex')]))[0].id;
  const [item] = await sql('SELECT id FROM purchase_invoice_item WHERE invoice_id = $1', [invoiceId]);
  const [row] = await sql(
    'INSERT INTO purchase_correction (economic_group_id, branch_id, invoice_id, supplier_id) VALUES ($1, $2, $3, $4) RETURNING id',
    [a.group.id, a.branch1.id, invoiceId, supplierId]);
  await sql(
    "INSERT INTO purchase_correction_line (economic_group_id, correction_id, invoice_item_id, field, invoice_value, correct_value) VALUES ($1, $2, $3, 'batch', 'L1 val. 01/2027', 'L2 val. 02/2028')",
    [a.group.id, row.id, item.id]);
  return { invoiceId, number, correctionId: row.id };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  emitter = { cnpj: branchCnpj(randomRoot(), 1), name: `DISTRIBUIDORA ZAP ${tag()} LTDA` };
  [{ id: supplierId }] = await sql(
    'INSERT INTO supplier (economic_group_id, cnpj, legal_name, trade_name, phone) VALUES ($1, $2, $3, $4, $5) RETURNING id',
    [a.group.id, emitter.cnpj, emitter.name, 'DISTRIBUIDORA ZAP', '4133337777']);
  buyer = await userWith('Comprador', ['purchases.order', 'purchases.view', 'purchases.manage'], a.branch1);
  instance = (await asUser(a.admin, 'SELECT app.whatsapp_prepare($1) AS n', [a.branch1.id]))[0].n;
  await asUser(a.admin, 'SELECT app.whatsapp_save($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
    hourlyLimit: 200, dailyLimit: 2000, intervalSeconds: 5, windowStart: '00:00', windowEnd: '23:59' })]);
  // O último minuto do dia também envia: o teste não depende da hora em que roda.
  await ownerPool.query("UPDATE branch_whatsapp SET window_end = '24:00' WHERE branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
  await asWorker('SELECT app.whatsapp_connection($1, $2, $3)', [instance, 'open', '554130001000@s.whatsapp.net']);
});
afterAll(closePools);

describe('pedido de compra por WhatsApp', () => {
  it('rascunho: passa a enviado, entra na fila com o resumo e o anexo, e o histórico registra', async () => {
    const one = await product('Dipirona');
    const two = await product('Amoxicilina');
    const id = await order([{ productId: one.id, quantity: 12 }, { productId: two.id, quantity: 3 }]);
    const messageId = await sendOrder(id);
    const row = await message(messageId);
    expect(row).toMatchObject({
      kind: 'purchase_order', attachment: 'purchase_order', status: 'pending', to_phone: '554133337777', to_name: 'DISTRIBUIDORA ZAP',
      supplier_id: supplierId, source_id: id, customer_id: null, requested_by: a.admin.id });
    expect(row.body).toContain('pedido de compra nº');
    expect(row.body).toContain('com 2 produtos');
    expect(row.body).toMatch(/- AMOXICILINA [0-9a-f]+: 3 un\.\n- DIPIRONA [0-9a-f]+: 12 un\./i);
    expect(row.body).toContain('PDF anexo');
    const [saved] = await sql('SELECT status, sent_at FROM purchase_order WHERE id = $1', [id]);
    expect(saved.status).toBe('sent');
    expect((await sql('SELECT kind FROM purchase_order_event WHERE order_id = $1 ORDER BY created_at, id', [id])).map((e) => e.kind))
      .toEqual(['created', 'sent', 'whatsapp']);
    // A rotina recebe o tipo do anexo e busca o texto do PDF.
    const claimed = (await claim()).find((c) => c.id === messageId);
    expect(claimed).toMatchObject({ attachment: 'purchase_order', to_phone: '554133337777' });
    const file = await attachment(messageId);
    expect(file.title).toMatch(/^Pedido de compra nº \d+$/);
    expect(file.file_name).toMatch(/^Pedido-de-compra-\d+\.pdf$/);
    expect(file.content).toContain(`Para: ${emitter.name.toUpperCase()}`);
    expect(file.content).toContain('Produtos (2):');
    expect(file.content).toMatch(new RegExp(`2\\. DIPIRONA [0-9A-F]+ - 12 un\\. - cód\\. de barras ${one.code}`, 'i'));
    expect(file.content).not.toMatch(/R\$|custo/i);
    await settle();
  });

  it('pedido já enviado pode ser mandado de novo, mas não com outro na fila; mais de 10 produtos resume', async () => {
    const items = [];
    for (let i = 0; i < 12; i += 1) items.push({ productId: (await product(`Produto ${String(i).padStart(2, '0')}`)).id, quantity: i + 1 });
    const id = await order(items);
    const first = await sendOrder(id);
    await expectCode(sendOrder(id), 'FA379');
    const body = (await message(first)).body;
    expect(body).toContain('com 12 produtos');
    expect(body.match(/^- /gm)).toHaveLength(10);
    expect(body).toContain('... e mais 2 no PDF.');
    await sql("UPDATE whatsapp_message SET status = 'canceled' WHERE id = $1", [first]);
    expect(await sendOrder(id)).toBeTruthy();
    expect((await sql("SELECT count(*)::int AS n FROM purchase_order_event WHERE order_id = $1 AND kind = 'sent'", [id]))[0].n).toBe(1);
    await settle();
  });

  it('recusa: sem a permissão de enviar, sem a do pedido, pedido cancelado, fornecedor sem telefone, outro grupo', async () => {
    const prod = await product('Recusa');
    const id = await order([{ productId: prod.id, quantity: 1 }]);
    // Quem faz pedidos mas não envia WhatsApp: recusa e o pedido continua rascunho.
    await expectCode(sendOrder(id, buyer), 'FA002');
    expect((await sql('SELECT status FROM purchase_order WHERE id = $1', [id]))[0].status).toBe('draft');
    const sender = await userWith('Só envia', ['whatsapp.send', 'purchases.view'], a.branch1);
    await expectCode(sendOrder(id, sender), 'FA006');
    await expectCode(sendOrder(id, b.admin), 'FA006');
    await sql('UPDATE supplier SET phone = NULL WHERE id = $1', [supplierId]);
    await expectCode(sendOrder(id), 'FA377');
    expect((await sql('SELECT status FROM purchase_order WHERE id = $1', [id]))[0].status).toBe('draft');
    await sql("UPDATE supplier SET phone = '4133337777' WHERE id = $1", [supplierId]);
    await asUser(a.admin, 'SELECT app.purchase_order_action($1, $2)', [id, 'cancel']);
    await expectCode(sendOrder(id), 'FA257');
  });

  it('pedido cancelado depois de entrar na fila: a mensagem não sai', async () => {
    const prod = await product('Cancelado');
    const id = await order([{ productId: prod.id, quantity: 1 }]);
    const messageId = await sendOrder(id);
    await asUser(a.admin, 'SELECT app.purchase_order_action($1, $2)', [id, 'cancel']);
    await claim();
    expect(await message(messageId)).toMatchObject({ status: 'canceled', last_error: 'O pedido foi cancelado ou encerrado' });
  });
});

describe('pedido de carta de correção por WhatsApp', () => {
  it('entra na fila com o anexo; quando sai, a pendência passa a pedida pelo WhatsApp', async () => {
    const { invoiceId, number, correctionId } = await correction();
    const messageId = await sendCorrection(invoiceId);
    const row = await message(messageId);
    expect(row).toMatchObject({ kind: 'correction_request', attachment: 'correction_request', source_id: invoiceId, supplier_id: supplierId, status: 'pending' });
    expect(row.body).toContain(`NF-e nº ${number}, série 1`);
    await expectCode(sendCorrection(invoiceId), 'FA379');
    const file = await attachment(messageId);
    expect(file).toMatchObject({ title: 'Pedido de carta de correção (CC-e)', file_name: 'Pedido-carta-de-correcao.pdf' });
    expect(file.content).toContain('o correto é "L2 val. 02/2028"');
    expect((await sql('SELECT status FROM purchase_correction WHERE id = $1', [correctionId]))[0].status).toBe('open');
    expect((await claim()).some((c) => c.id === messageId && c.attachment === 'correction_request')).toBe(true);
    expect((await asWorker('SELECT app.whatsapp_result($1, $2, $3) AS s', [messageId, 'sent', 'MSG-CCE']))[0].s).toBe('sent');
    expect((await sql('SELECT status, request_channel, requested_by, requested_at FROM purchase_correction WHERE id = $1', [correctionId]))[0])
      .toMatchObject({ status: 'requested', request_channel: 'whatsapp', requested_by: a.admin.id, requested_at: expect.any(Date) });
    // Já pedida: dá para mandar de novo, e a situação não muda.
    const again = await sendCorrection(invoiceId);
    expect(again).toBeTruthy();
    await settle();
  });

  it('recusa sem as permissões e com a pendência resolvida; resolvida depois de entrar na fila, não sai', async () => {
    const { invoiceId, correctionId } = await correction();
    await expectCode(sendCorrection(invoiceId, buyer), 'FA002');
    await expectCode(sendCorrection(invoiceId, b.admin), 'FA006');
    const messageId = await sendCorrection(invoiceId);
    await asUser(a.admin, 'SELECT app.dismiss_purchase_correction($1, $2)', [invoiceId, 'A contabilidade dispensou']);
    await claim();
    expect(await message(messageId)).toMatchObject({ status: 'canceled', last_error: 'A pendência da carta de correção já foi resolvida' });
    await expectCode(sendCorrection(invoiceId), 'FA818');
    expect(correctionId).toBeTruthy();
  });

  it('o anexo só é entregue à rotina', async () => {
    const { invoiceId } = await correction();
    const messageId = await sendCorrection(invoiceId);
    await expectCode(asUser(a.admin, 'SELECT * FROM app.whatsapp_attachment($1)', [messageId]), 'FA002');
    await settle();
  });
});
