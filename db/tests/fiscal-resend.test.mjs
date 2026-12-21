import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Reenvio das notas (0303): filtro da nota na lista de vendas, vários pedidos ao caixa de uma vez, a
// trava por nota do reenvio pela central e a plataforma, que dentro do cliente só reenvia.

let a;
let b;
let operator;
let manager;
let product;
let platform;
const caixa = {};
let clockMs = Date.now();
let sequence = 0;
let saleNumber = randomInt(1000, 900000);
let noteNumber = randomInt(1000, 900000);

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
const XML = `<nfeProc versao="4.00">${'x'.repeat(200)}</nfeProc>`;

async function run(pool, setup, sql, params = []) {
  const client = await pool.connect();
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
const asUser = (user, sql, params) => run(appPool, (c) => setUser(c, user.id), sql, params);
/** Direto na tabela, sem a permissão da API no caminho: só os gatilhos. */
const direct = (user, sql, params) => run(ownerPool, (c) => setUser(c, user.id), sql, params);
const asWorker = (sql, params) => run(appPool, (c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'fiscal', true)"), sql, params);

async function push(terminal, kind, payload) {
  sequence += 1;
  const rows = await run(appPool, (c) => setTerminal(c, terminal.id), 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
    { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind, payload },
  ])]);
  expect(rows[0].r.results[0]).toMatchObject({ status: 'applied' });
}
async function newSale(terminal = a.terminal1) {
  saleNumber += 1;
  const id = uuidV7();
  await push(terminal, 'sale', {
    id, number: saleNumber, cash_session_id: caixa[terminal.id].session, operator_id: operator.id, customer_id: null,
    sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, barcode_id: null, quantity: 1, unit_price: 10, discount: 0, total: 10, batch_id: null, release: null }],
    payments: [{ id: uuidV7(), method: 'cash', amount: 10, change: 0 }], subtotal: 10, discount_total: 0, total: 10,
  });
  return id;
}
/** Venda com a nota numa situação. */
async function noted(status, terminal = a.terminal1) {
  const saleId = await newSale(terminal);
  noteNumber += 1;
  const id = uuidV7();
  const open = status !== 'authorized';
  await push(terminal, 'nfce', {
    id, sale_id: saleId, series: caixa[terminal.id].series, number: noteNumber,
    access_key: Array.from({ length: 44 }, () => randomInt(10)).join(''), environment: 2, emission_type: status === 'contingency' ? 9 : 1,
    status, protocol: open ? null : '135260000000001', status_code: status === 'rejected' ? '778' : null, reason: status === 'rejected' ? 'NCM inexistente' : null,
    xml: XML, emitted_at: new Date().toISOString(), authorized_at: open ? null : new Date().toISOString(),
  });
  return { saleId, id };
}
const authorized = (protocol = '135260000000555') => JSON.stringify({
  kind: 'authorized', protocol, authorized_at: new Date().toISOString(), xml: XML, status_code: '100', reason: 'Autorizado',
});
const start = (user, id) => asUser(user, 'SELECT app.fiscal_resend_start($1) AS id', [id]);
const result = (user, id, json) => asUser(user, 'SELECT app.fiscal_resend_result_checked($1, $2::jsonb) AS r', [id, json]).then((r) => r[0].r);
const document = async (id) => (await ownerPool.query('SELECT * FROM fiscal_document WHERE id = $1', [id])).rows[0];
const audit = async (user, saleId, kind) => (await asUser(user, 'SELECT app.sale_audit($1) AS a', [saleId]))[0].a.filter((e) => e.kind === kind).map((e) => e.data);
const many = (user, ids) => asUser(user, 'SELECT * FROM app.request_nfce_resend_many($1::uuid[])', [ids]);

/** A plataforma entra no cliente para alterar; devolve o usuário dela lá dentro. */
async function enter(group, change = true) {
  const hash = randomBytes(32).toString('hex');
  await ownerPool.query('INSERT INTO user_session (user_id, token_hash) VALUES ($1, $2)', [platform.id, hash]);
  await asUser(platform, 'SELECT app.enter_tenant($1, $2, $3, $4)', [hash, group.id, change, change ? 'Reenviar notas paradas' : null]);
  const me = (await ownerPool.query('SELECT app.validate_session($1) AS r', [hash])).rows[0].r;
  return { id: me.userId, permissions: me.permissions, name: `${platform.name} (Suri)`.toUpperCase(), leave: () => asUser(platform, 'SELECT app.leave_tenant($1)', [hash]) };
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const user = async (name) => (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${randomInt(1e6)}`])).rows[0];
  operator = await user('Operador');
  for (const branch of [a.branch1, a.branch2]) {
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [operator.id, await roleOf('OPERADOR DE CAIXA'), branch.id]);
  }
  // Vê as vendas da filial 1, sem a permissão de pedir o reenvio.
  manager = await user('Gerente');
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [manager.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [manager.id, a.managerRole.id]);
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto reenvio ${randomInt(1e6)}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [product]);
  for (const terminal of [a.terminal1, a.terminal2]) {
    const session = uuidV7();
    const { rows: [series] } = await ownerPool.query("SELECT series FROM terminal_fiscal_series WHERE terminal_id = $1 AND model = '65' AND deleted_at IS NULL", [terminal.id]);
    caixa[terminal.id] = { session, series: series.series };
    await push(terminal, 'cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 0 });
  }
  // Quem administra a plataforma é de outro grupo.
  platform = b.admin;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(async () => {
  await ownerPool.query('UPDATE platform_admin SET deleted_at = now() WHERE user_id = $1', [platform.id]);
  await closePools();
});

describe('situação da nota na lista de vendas', () => {
  it('filtra cada situação e o que está sem autorização, sem as canceladas; a chamada antiga continua', async () => {
    const pending = await newSale();
    const rejected = (await noted('rejected')).saleId;
    const contingency = (await noted('contingency')).saleId;
    const done = (await noted('authorized')).saleId;
    const canceled = await newSale();
    await ownerPool.query("UPDATE sale SET canceled_at = now(), canceled_by = $2, cancel_reason = 'Cliente desistiu da compra' WHERE id = $1", [canceled, operator.id]);
    const all = [pending, rejected, contingency, done, canceled];
    const list = async (fiscal, user = a.admin) =>
      (await asUser(user, 'SELECT id FROM app.list_sales(NULL, NULL, NULL, NULL, $1)', [fiscal])).map((r) => r.id).filter((id) => all.includes(id)).sort();
    expect(await list(null)).toEqual([...all].sort());
    expect(await list('unauthorized')).toEqual([pending, rejected, contingency].sort());
    expect(await list('pending')).toEqual([pending, canceled].sort());
    expect(await list('rejected')).toEqual([rejected]);
    expect(await list('contingency')).toEqual([contingency]);
    expect(await list('authorized')).toEqual([done]);
    expect(await list('canceled')).toEqual([]);
    expect(await list('unauthorized', b.admin)).toEqual([]);
    // Quem chama com os quatro parâmetros de antes recebe tudo.
    const before = await asUser(a.admin, 'SELECT id FROM app.list_sales(NULL, NULL, NULL, NULL)');
    expect(all.every((id) => before.some((r) => r.id === id))).toBe(true);
  });

  it('diz quais vendas podem ser pedidas ao caixa: situação, permissão na filial e nenhum pedido aberto', async () => {
    const first = await newSale();
    const other = await newSale(a.terminal2);
    const done = (await noted('authorized')).saleId;
    const flags = async (user, id) => {
      const row = (await asUser(user, 'SELECT * FROM app.list_sales()')).find((r) => r.id === id);
      return row && [row.can_resend, row.resend_requested];
    };
    expect(await flags(a.admin, first)).toEqual([true, false]);
    expect(await flags(a.admin, other)).toEqual([true, false]);
    expect(await flags(a.admin, done)).toEqual([false, false]);
    expect(await flags(manager, first)).toEqual([false, false]);
    await asUser(a.admin, 'SELECT app.request_nfce_resend($1)', [first]);
    expect(await flags(a.admin, first)).toEqual([false, true]);
  });
});

describe('vários pedidos ao caixa de uma vez', () => {
  it('cada venda com o seu resultado; quem não pode não derruba as outras', async () => {
    const good = [await newSale(), (await noted('rejected')).saleId, await newSale(a.terminal2)];
    const done = (await noted('authorized')).saleId;
    const asked = await newSale();
    await asUser(a.admin, 'SELECT app.request_nfce_resend($1)', [asked]);
    const missing = uuidV7();
    const rows = await many(a.admin, [...good, done, asked, missing, good[0]]);
    expect(rows).toHaveLength(6);
    const by = Object.fromEntries(rows.map((r) => [r.sale_id, r]));
    for (const id of good) expect(by[id]).toMatchObject({ error_code: null, request_id: expect.any(String), sale_code: expect.any(String) });
    expect(by[done]).toMatchObject({ error_code: 'FA696', request_id: null });
    expect(by[asked]).toMatchObject({ error_code: 'FA697', request_id: null });
    expect(by[missing]).toMatchObject({ error_code: 'FA006', sale_code: null });
    const { rows: open } = await ownerPool.query("SELECT sale_id FROM nfce_resend_request WHERE sale_id = ANY ($1) AND status = 'pending'", [[...good, done, asked]]);
    expect(open.map((r) => r.sale_id).sort()).toEqual([...good, asked].sort());
  });

  it('sem a permissão, de outra filial ou de outro cliente: recusa por venda, sem dizer qual é', async () => {
    const mine = await newSale();
    const other = await newSale(a.terminal2);
    expect(await many(manager, [mine])).toMatchObject([{ sale_id: mine, error_code: 'FA002' }]);
    expect(await many(manager, [other])).toMatchObject([{ sale_id: other, sale_code: null, error_code: 'FA006' }]);
    expect(await many(b.admin, [mine])).toMatchObject([{ sale_id: mine, sale_code: null, error_code: 'FA006' }]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM nfce_resend_request WHERE sale_id = ANY ($1)', [[mine, other]])).rows[0].n).toBe(0);
  });

  it('de 1 a 200 vendas', async () => {
    for (const ids of [[], null, [null], Array.from({ length: 201 }, uuidV7)]) {
      await expect(many(a.admin, ids)).rejects.toSatisfy(hasCode('FA005'));
    }
  });
});

describe('trava e registro do reenvio pela central', () => {
  it('uma tentativa por nota de cada vez, entre pessoas e a rotina; cada uma fica na auditoria com quem pediu', async () => {
    const note = await noted('contingency');
    await start(a.admin, note.id);
    await expect(start(a.secondAdmin, note.id)).rejects.toSatisfy(hasCode('FA395'));
    await expect(asWorker('SELECT app.fiscal_resend_start($1)', [note.id])).rejects.toSatisfy(hasCode('FA395'));
    expect(await result(a.admin, note.id, JSON.stringify({ kind: 'unavailable', reason: 'Sem resposta da Sefaz.' }))).toBe('unavailable');
    await asWorker('SELECT app.fiscal_resend_start($1)', [note.id]);
    await asWorker('SELECT app.fiscal_resend_result_checked($1, $2::jsonb)', [note.id, JSON.stringify({ kind: 'rejected', status_code: '778', reason: 'NCM inexistente' })]);
    await start(a.secondAdmin, note.id);
    expect(await result(a.secondAdmin, note.id, authorized())).toBe('authorized');
    expect(await audit(a.admin, note.saleId, 'nfce_resend')).toEqual([
      { status: 'unavailable', message: 'Sem resposta da Sefaz.', by: a.admin.name, automatic: false },
      { status: 'refused', message: '778 NCM inexistente', by: null, automatic: true },
      { status: 'authorized', message: null, by: a.secondAdmin.name, automatic: false },
    ]);
    // Autorizada: não há o que reenviar.
    await expect(start(a.admin, note.id)).rejects.toSatisfy(hasCode('FA753'));
  });

  it('dois ao mesmo tempo: só um consegue', async () => {
    const note = await noted('pending');
    const tries = await Promise.allSettled([start(a.admin, note.id), start(a.secondAdmin, note.id)]);
    expect(tries.map((t) => t.status).sort()).toEqual(['fulfilled', 'rejected']);
    expect(hasCode('FA395')(tries.find((t) => t.status === 'rejected').reason)).toBe(true);
  });

  it('a reserva vence em 5 minutos; a que nem foi à Sefaz não muda a nota', async () => {
    const note = await noted('pending');
    await start(a.admin, note.id);
    await ownerPool.query('ALTER TABLE fiscal_resend_attempt DISABLE TRIGGER block_immutable_columns');
    try {
      await ownerPool.query("UPDATE fiscal_resend_attempt SET started_at = now() - interval '6 minutes' WHERE fiscal_document_id = $1", [note.id]);
    } finally {
      await ownerPool.query('ALTER TABLE fiscal_resend_attempt ENABLE TRIGGER block_immutable_columns');
    }
    await start(a.secondAdmin, note.id);
    const before = await document(note.id);
    expect(await result(a.secondAdmin, note.id, JSON.stringify({ kind: 'failed', reason: 'Filial sem certificado (FA943)' }))).toBe('failed');
    expect(await document(note.id)).toEqual(before);
    expect((await audit(a.admin, note.saleId, 'nfce_resend')).map((d) => d.status)).toEqual(['expired', 'failed']);
    // Já fechada: dá para tentar de novo.
    await start(a.admin, note.id);
  });

  it('o caixa autorizou no meio: o resultado de quem começou é aceito e nada volta atrás', async () => {
    const note = await noted('pending');
    await start(a.admin, note.id);
    await asWorker('SELECT app.fiscal_resend_result_checked($1, $2::jsonb)', [note.id, authorized('135260000000777')]);
    expect(await result(a.admin, note.id, JSON.stringify({ kind: 'rejected', status_code: '539', reason: 'Duplicidade' }))).toBe('authorized');
    expect(await document(note.id)).toMatchObject({ status: 'authorized', protocol: '135260000000777' });
  });

  it('sem permissão, de outro cliente ou direto na tabela: recusa', async () => {
    const note = await noted('rejected');
    await expect(start(operator, note.id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(start(b.admin, note.id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(asUser(a.admin, 'SELECT id FROM app.fiscal_resend_start($1) AS id', [uuidV7()])).rejects.toSatisfy(hasCode('FA006'));
    await expect(asUser(a.admin, "UPDATE fiscal_resend_attempt SET result = 'failed'")).rejects.toThrow();
    const listed = async (user) => (await asUser(user, 'SELECT * FROM app.list_fiscal_documents()')).find((r) => r.id === note.id)?.can_resend;
    expect(await listed(a.admin)).toBe(true);
    expect(await listed(manager)).toBe(false);
    expect(await listed(b.admin)).toBeUndefined();
  });
});

describe('a plataforma dentro do cliente', () => {
  it('reenvia pelos dois caminhos, um ou vários, e a auditoria mostra quem foi', async () => {
    const support = await enter(a.group);
    expect(support.permissions).toEqual(expect.arrayContaining(['fiscal.void', 'fiscal.pdv_resend']));
    const [one, two, three] = [await newSale(), await newSale(), await newSale(a.terminal2)];
    // É o que faz a caixa de seleção e o botão aparecerem para ela.
    expect((await asUser(support, 'SELECT * FROM app.list_sales()')).find((r) => r.id === two)?.can_resend).toBe(true);
    await asUser(support, 'SELECT app.request_nfce_resend($1)', [one]);
    expect((await many(support, [one, two, three])).map((r) => [r.sale_id, r.error_code]).sort())
      .toEqual([[one, 'FA697'], [two, null], [three, null]].sort());
    expect(await audit(a.admin, two, 'nfce_resend_requested')).toEqual([{ by: support.name }]);

    const refused = await noted('rejected');
    expect((await asUser(support, 'SELECT * FROM app.list_fiscal_documents()')).find((r) => r.id === refused.id)?.can_resend).toBe(true);
    await start(support, refused.id);
    expect(await result(support, refused.id, JSON.stringify({ kind: 'rejected', status_code: '778', reason: 'NCM inexistente' }))).toBe('rejected');
    await start(support, refused.id);
    expect(await result(support, refused.id, authorized())).toBe('authorized');
    expect(await document(refused.id)).toMatchObject({ status: 'authorized', updated_by: support.id });
    expect((await ownerPool.query('SELECT fiscal_status FROM sale WHERE id = $1', [refused.saleId])).rows[0].fiscal_status).toBe('authorized');
    expect(await audit(a.admin, refused.saleId, 'nfce_resend')).toMatchObject([{ status: 'refused', by: support.name }, { status: 'authorized', by: support.name }]);
    await support.leave();
  });

  it('o resto das notas continua recusado, mesmo com um reenvio dela em andamento', async () => {
    const support = await enter(a.group);
    const note = await noted('rejected');
    const done = await noted('authorized');
    const fa529 = hasCode('FA529');
    const event = JSON.stringify({ reason: 'Cliente desistiu da compra', protocol: '1352600', status_code: '135', xml: XML, registered_at: new Date().toISOString() });
    // Resultado sem ter começado o reenvio.
    await expect(result(support, note.id, authorized())).rejects.toSatisfy(fa529);
    await start(support, note.id);
    for (const [sql, params] of [
      ["SELECT * FROM app.fiscal_action_context($1, 'consult')", [note.id]],
      ["SELECT * FROM app.fiscal_action_context($1, 'cancel')", [done.id]],
      ['SELECT app.fiscal_consult_result($1, $2::jsonb)', [note.id, authorized()]],
      ['SELECT app.fiscal_consult_canceled($1, $2::jsonb)', [done.id, event]],
      ['SELECT app.fiscal_cancel_register($1, $2::jsonb)', [done.id, event]],
      ['SELECT app.dismiss_fiscal_alert($1)', [note.id]],
    ]) {
      await expect(asUser(support, sql, params), sql).rejects.toSatisfy(fa529);
    }
    for (const change of ["status = 'canceled'", 'alert_dismissed_at = now()', "cancel_note = 'x'", 'emission_type = 9', 'resend_attempts = 5']) {
      await expect(direct(support, `UPDATE fiscal_document SET ${change} WHERE id = $1`, [note.id]), change).rejects.toSatisfy(fa529);
    }
    await expect(direct(support, "UPDATE fiscal_document SET reason = 'x' WHERE id = $1", [done.id])).rejects.toSatisfy(fa529);
    const sale = (await ownerPool.query('SELECT * FROM sale WHERE id = $1', [note.saleId])).rows[0];
    const ask = 'INSERT INTO nfce_resend_request (economic_group_id, branch_id, terminal_id, sale_id, requested_by) VALUES ($1, $2, $3, $4, $5)';
    // Pedido em nome de outra pessoa.
    await expect(direct(support, ask, [a.group.id, sale.branch_id, sale.terminal_id, sale.id, a.admin.id])).rejects.toSatisfy(fa529);
    // O cliente faz o que é dele.
    await asUser(a.admin, "SELECT * FROM app.fiscal_action_context($1, 'consult')", [note.id]);
    await asUser(a.admin, 'SELECT app.dismiss_fiscal_alert($1)', [note.id]);
    await support.leave();
  });

  it('só dentro do cliente em que entrou e enquanto a entrada vale; o que ela começou ainda grava o resultado', async () => {
    const support = await enter(a.group);
    const note = await noted('contingency');
    const going = await noted('contingency');
    const sale = await newSale();
    await start(support, going.id);
    await support.leave();
    // Saiu: nada novo.
    await expect(start(support, note.id)).rejects.toSatisfy(hasCode('FA529'));
    await expect(asUser(support, 'SELECT app.request_nfce_resend($1)', [sale])).rejects.toSatisfy(hasCode('FA529'));
    await expect(many(support, [sale])).rejects.toSatisfy(hasCode('FA529'));
    // A ida à Sefaz que já estava no caminho não se perde.
    expect(await result(support, going.id, authorized())).toBe('authorized');
    // Só vendo não abre a entrada de alterar.
    await enter(a.group, false);
    await expect(start(support, note.id)).rejects.toSatisfy(hasCode('FA529'));
    // Fora da plataforma, também não, mesmo com a entrada aberta.
    const again = await enter(a.group);
    expect(again.id).toBe(support.id);
    await ownerPool.query('UPDATE platform_admin SET deleted_at = now() WHERE user_id = $1', [platform.id]);
    try {
      await expect(start(support, note.id)).rejects.toSatisfy(hasCode('FA529'));
    } finally {
      await ownerPool.query('UPDATE platform_admin SET deleted_at = NULL WHERE user_id = $1', [platform.id]);
    }
    // De fora, com o próprio usuário, o administrador da plataforma não alcança a nota do cliente.
    await expect(start(platform, note.id)).rejects.toSatisfy(hasCode('FA006'));
    await start(support, note.id);
    await again.leave();
  });
});
