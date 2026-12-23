import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot, setUser } from './helpers.mjs';

// WhatsApp, entrega 2 parte C (0289): mensagem avulsa pelo cadastro do cliente e do fornecedor.
// Uma pessoa, uma mensagem, pelo telefone do cadastro, com a permissão whatsapp.send.

let a;
let b;
let sender;
let viewer;
let instance;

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
const consent = (customerId, granted, group = a.group) => sql(
  "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'whatsapp', $3, 'store')",
  [group.id, customerId, granted],
);
async function customer({ phone = `4199${randomInt(1000000, 9999999)}`, granted = true, group = a.group } = {}) {
  const [row] = await sql(
    "INSERT INTO customer (economic_group_id, person_type, document, name, phone) VALUES ($1, 'individual', $3, $2, $4) RETURNING id",
    [group.id, `Joana Avulsa ${randomInt(1e6)}`, cpf(), phone],
  );
  if (granted !== null) await consent(row.id, granted, group);
  return row.id;
}
async function supplier({ phone = `4133${randomInt(100000, 999999)}`, group = a.group } = {}) {
  const [row] = await sql('INSERT INTO supplier (economic_group_id, cnpj, legal_name, trade_name, phone) VALUES ($1, $2, $3, $4, $5) RETURNING id',
    [group.id, branchCnpj(randomRoot(), 1), 'DISTRIBUIDORA AVULSA LTDA', 'DISTRIBUIDORA AVULSA', phone]);
  return row.id;
}
async function userWith(name, permissions, branch) {
  const [role] = await sql('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${randomInt(1e6)}`]);
  await sql('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [role.id, permissions]);
  const [user] = await sql('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, name]);
  await sql('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await sql('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch.id]);
  return user;
}
const send = async (target, id, body = 'Olá, seu pedido chegou.', user = sender, branch = a.branch1) =>
  (await asUser(user, 'SELECT app.whatsapp_send($1, $2, $3, $4) AS id', [branch.id, target, id, body]))[0].id;
const info = async (target, id, user = sender) => (await asUser(user, 'SELECT app.whatsapp_recipient($1, $2) AS r', [target, id]))[0].r;
const message = async (id) => (await sql('SELECT * FROM whatsapp_message WHERE id = $1', [id]))[0];
const claim = (now = new Date(Date.now() + 60_000)) => asWorker('SELECT * FROM app.whatsapp_claim($1)', [now]);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  sender = await userWith('Atendente', ['whatsapp.send', 'customers.view', 'purchases.view'], a.branch1);
  viewer = await userWith('Só consulta', ['customers.view', 'purchases.view'], a.branch1);
  instance = (await asUser(a.admin, 'SELECT app.whatsapp_prepare($1) AS n', [a.branch1.id]))[0].n;
  await asUser(a.admin, 'SELECT app.whatsapp_save($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
    hourlyLimit: 200, dailyLimit: 2000, intervalSeconds: 5, windowStart: '00:00', windowEnd: '23:59' })]);
  // O último minuto do dia também envia: o teste não depende da hora em que roda.
  await ownerPool.query("UPDATE branch_whatsapp SET window_end = '24:00' WHERE branch_id = $1 AND deleted_at IS NULL", [a.branch1.id]);
  await asWorker('SELECT app.whatsapp_connection($1, $2, $3)', [instance, 'open', '554130001000@s.whatsapp.net']);
});
afterAll(closePools);

describe('mensagem avulsa', () => {
  it('cliente que autorizou: entra na fila com o texto como foi escrito, para o telefone do cadastro', async () => {
    const id = await customer({ phone: '41999990001' });
    const messageId = await send('customer', id, '  Olá, seu pedido chegou.  ');
    expect(await message(messageId)).toMatchObject({
      kind: 'manual', status: 'pending', to_phone: '5541999990001', body: 'Olá, seu pedido chegou.', customer_id: id, supplier_id: null,
      branch_id: a.branch1.id, sender_branch_id: a.branch1.id, requested_by: sender.id,
    });
    expect((await claim()).some((row) => row.id === messageId)).toBe(true);
  });

  it('fornecedor: vai para o telefone do cadastro, sem consentimento', async () => {
    const id = await supplier({ phone: '4133334444' });
    const messageId = await send('supplier', id, 'Bom dia, segue o pedido.');
    expect(await message(messageId)).toMatchObject({
      kind: 'manual', to_phone: '554133334444', to_name: 'DISTRIBUIDORA AVULSA', supplier_id: id, customer_id: null });
  });

  it('uma mensagem na fila por pessoa: a segunda recusa até a primeira sair ou ser cancelada', async () => {
    const id = await supplier();
    const first = await send('supplier', id);
    await expectCode(send('supplier', id, 'De novo.'), 'FA379');
    await sql("UPDATE whatsapp_message SET status = 'canceled' WHERE id = $1", [first]);
    expect(await send('supplier', id, 'Agora vai.')).toBeTruthy();
  });

  it('recusa: sem autorização do cliente, sem telefone, número bloqueado, texto vazio ou longo, destino inválido', async () => {
    await expectCode(send('customer', await customer({ granted: null })), 'FA378');
    await expectCode(send('customer', await customer({ granted: false })), 'FA378');
    await expectCode(send('customer', await customer({ phone: null })), 'FA377');
    await expectCode(send('supplier', await supplier({ phone: null })), 'FA377');
    const blocked = await supplier({ phone: '4133335555' });
    await asUser(a.admin, 'SELECT app.whatsapp_block($1, $2)', ['4133335555', 'Pediu para sair']);
    await expectCode(send('supplier', blocked), 'FA366');
    const ok = await supplier();
    await expectCode(send('supplier', ok, '   '), 'FA368');
    await expectCode(send('supplier', ok, 'x'.repeat(4097)), 'FA368');
    await expectCode(send('outro', ok), 'FA005');
    await expectCode(send('supplier', '018f0000-0000-7000-8000-000000000000'), 'FA006');
  });

  it('permissão: precisa de whatsapp.send na filial e de ver o cadastro; outro grupo não alcança; filial sem WhatsApp recusa', async () => {
    const id = await supplier();
    await expectCode(send('supplier', id, 'Olá.', viewer), 'FA002');
    await expectCode(send('supplier', id, 'Olá.', sender, a.branch2), 'FA002');
    const onlySend = await userWith('Sem cadastro', ['whatsapp.send'], a.branch1);
    await expectCode(send('supplier', id, 'Olá.', onlySend), 'FA002');
    await expectCode(send('customer', await customer(), 'Olá.', onlySend), 'FA002');
    await expectCode(send('supplier', await supplier({ group: b.group })), 'FA006');
    await expectCode(send('customer', await customer({ group: b.group })), 'FA006');
    await expectCode(send('supplier', id, 'Olá.', a.admin, a.branch2), 'FA365');
  });

  it('consentimento retirado depois de entrar na fila: a mensagem não sai', async () => {
    const id = await customer();
    const messageId = await send('customer', id);
    await consent(id, false);
    await claim();
    expect(await message(messageId)).toMatchObject({ status: 'canceled', last_error: 'O cliente retirou a autorização' });
  });

  it('a tela do cadastro recebe o telefone mascarado, a autorização, as filiais e as últimas mensagens', async () => {
    const id = await customer({ phone: '41999990002' });
    const messageId = await send('customer', id, 'Primeira.');
    const data = await info('customer', id);
    expect(data).toMatchObject({ can_send: true, phone: '5541*****0002', consent: true, blocked: false });
    expect(data.branches).toEqual([{ branch_id: a.branch1.id, branch_name: a.branch1.name, connected: true }]);
    expect(data.recent).toHaveLength(1);
    expect(data.recent[0]).toMatchObject({ id: messageId, body: 'Primeira.', status: 'pending', requested_by: 'ATENDENTE' });
    const supplierId = await supplier({ phone: null });
    expect(await info('supplier', supplierId)).toMatchObject({ can_send: true, phone: null, consent: null, branches: data.branches, recent: [] });
    // Sem a permissão de enviar, a tela só sabe que não pode.
    expect(await info('customer', id, viewer)).toEqual({ can_send: false });
    await expectCode(info('customer', await customer({ group: b.group })), 'FA006');
  });
});
