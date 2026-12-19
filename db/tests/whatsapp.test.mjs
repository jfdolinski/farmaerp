import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// WhatsApp, entrega 1 (0286): um número por filial, a fila de envio e o ritmo controlado pelo banco.

let a;
let b;
let plain;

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
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'whatsapp', true)"), sql, params);
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const sql = async (text, params) => (await ownerPool.query(text, params)).rows;

const LIMITS = { hourlyLimit: 30, dailyLimit: 200, intervalSeconds: 30, windowStart: '08:00', windowEnd: '20:00' };
// Momento em Brasília (UTC-3).
const at = (clock, day = '2026-03-10') => `${day}T${clock.length === 5 ? `${clock}:00` : clock}-03:00`;
const prepare = async (branch, user = a.admin) => (await asUser(user, 'SELECT app.whatsapp_prepare($1) AS n', [branch.id]))[0].n;
const save = (branch, data = {}, user = a.admin) => asUser(user, 'SELECT app.whatsapp_save($1, $2::jsonb)', [branch.id, JSON.stringify({ ...LIMITS, ...data })]);
const connect = (instance, state = 'open', phone = '554130001000@s.whatsapp.net') =>
  asWorker('SELECT app.whatsapp_connection($1, $2, $3) AS ok', [instance, state, phone]);
const enqueue = async (branch, phone, body = 'Olá, teste.', name = null, user = a.admin) =>
  (await asUser(user, 'SELECT app.whatsapp_enqueue($1, $2, $3, $4) AS id', [branch.id, phone, name, body]))[0].id;
const claim = (now) => asWorker('SELECT * FROM app.whatsapp_claim($1)', [now]);
const result = async (id, outcome, external = null, error = null) =>
  (await asWorker('SELECT app.whatsapp_result($1, $2, $3, $4) AS s', [id, outcome, external, error]))[0].s;
const message = async (id) => (await sql('SELECT * FROM whatsapp_message WHERE id = $1', [id]))[0];
const account = async (branch) => (await sql('SELECT * FROM branch_whatsapp WHERE branch_id = $1 AND deleted_at IS NULL', [branch.id]))[0];
const branches = async (user = a.admin, now = at('10:00')) => (await asUser(user, 'SELECT app.whatsapp_branches($1) AS b', [now]))[0].b;
// Só as mensagens deste grupo de teste (outros arquivos podem ter filas próprias).
const mine = (rows, instance) => rows.filter((row) => row.instance_name === instance);
// Tira da frente as tentativas e os envios anteriores do número, para o teste seguinte começar limpo.
const settle = (branch) =>
  sql("UPDATE whatsapp_message SET status = 'canceled', sent_at = NULL, last_attempt_at = NULL WHERE sender_branch_id = $1", [branch.id]);

let instance1;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const [{ id }] = await sql("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Sem perfil') RETURNING id", [a.group.id]);
  await sql('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [id, a.branch1.id]);
  plain = { id };
  instance1 = await prepare(a.branch1);
  await connect(instance1);
});
afterAll(closePools);

describe('número da filial', () => {
  it('a filial ganha a conexão com os limites padrão; o serviço avisa conectado, com o número', async () => {
    expect(instance1).toBe(`suri-${a.branch1.id.replaceAll('-', '')}`);
    expect(await account(a.branch1)).toMatchObject({
      status: 'connected', phone: '554130001000', hourly_limit: 30, daily_limit: 200, interval_seconds: 30,
      window_start: '08:00:00', window_end: '20:00:00', paused_until: null,
    });
    // Aviso de uma conexão que não é nossa não muda nada.
    expect(await connect('suri-00000000000000000000000000000000')).toEqual([{ ok: false }]);
    await expect(connect(instance1, 'outro')).rejects.toSatisfy(hasCode('FA005'));
    const row = (await branches()).find((r) => r.branch_id === a.branch1.id);
    expect(row).toMatchObject({ configured: true, status: 'connected', phone: '554130001000', uses_branch_id: null, window_start: '08:00', pending: 0 });
    expect((await branches()).find((r) => r.branch_id === a.branch2.id)).toMatchObject({ configured: false, status: 'disconnected', hourly_limit: 30 });
  });

  it('limites: valores fora da faixa recusam', async () => {
    await save(a.branch1, { hourlyLimit: 10, dailyLimit: 50, intervalSeconds: 5, windowStart: '09:00', windowEnd: '18:30' });
    expect(await account(a.branch1)).toMatchObject({ hourly_limit: 10, daily_limit: 50, interval_seconds: 5, window_start: '09:00:00', window_end: '18:30:00' });
    for (const bad of [{ hourlyLimit: 0 }, { hourlyLimit: 201 }, { dailyLimit: 2001 }, { hourlyLimit: 50, dailyLimit: 40 }, { intervalSeconds: 4 },
      { windowStart: '20:00', windowEnd: '08:00' }, { windowStart: 'x' }, { hourlyLimit: 'muitas' }]) {
      await expect(save(a.branch1, bad)).rejects.toSatisfy(hasCode('FA369'));
    }
    await save(a.branch1);
  });

  it('a filial pode usar o número de outra do grupo, se não tiver o seu conectado', async () => {
    // A filial 1 está conectada: precisa desconectar antes de usar o de outra.
    await prepare(a.branch2);
    await expect(save(a.branch1, { usesBranchId: a.branch2.id })).rejects.toSatisfy(hasCode('FA374'));
    await expect(save(a.branch2, { usesBranchId: a.branch2.id })).rejects.toSatisfy(hasCode('FA373'));
    await expect(save(a.branch2, { usesBranchId: b.branch1.id })).rejects.toSatisfy(hasCode('FA373'));
    await save(a.branch2, { usesBranchId: a.branch1.id });
    const row = (await branches()).find((r) => r.branch_id === a.branch2.id);
    expect(row).toMatchObject({ uses_branch_id: a.branch1.id, status: 'connected', phone: '554130001000' });
    // Quem usa o de outra não liga número próprio, e ninguém pode usar o dela.
    await expect(prepare(a.branch2)).rejects.toSatisfy(hasCode('FA375'));
    // A mensagem da filial 2 sai pelo número da filial 1.
    const id = await enqueue(a.branch2, '(41) 99999-0001');
    expect(await message(id)).toMatchObject({ branch_id: a.branch2.id, sender_branch_id: a.branch1.id, to_phone: '5541999990001' });
    await save(a.branch2, { usesBranchId: null });
    expect(await prepare(a.branch2)).toMatch(/^suri-/);
    await settle(a.branch1);
  });
});

describe('fila', () => {
  it('entrada: telefone ganha o 55, o nome vai em maiúsculas e o texto fica como foi escrito', async () => {
    const id = await enqueue(a.branch1, '041 99999-0002', '  Olá, Maria!  ', 'maria da silva');
    expect(await message(id)).toMatchObject({ to_phone: '5541999990002', to_name: 'MARIA DA SILVA', body: 'Olá, Maria!', status: 'pending', kind: 'test', requested_by: a.admin.id });
    for (const phone of ['', '9999', '1234567890123456', 'abc']) {
      await expect(enqueue(a.branch1, phone)).rejects.toSatisfy(hasCode('FA367'));
    }
    await expect(enqueue(a.branch1, '41999990002', '   ')).rejects.toSatisfy(hasCode('FA368'));
    await expect(enqueue(a.branch1, '41999990002', 'x'.repeat(4097))).rejects.toSatisfy(hasCode('FA368'));
    // Filial sem WhatsApp configurado.
    const [{ id: other }] = await sql('SELECT id FROM branch WHERE id = $1', [b.branch1.id]);
    await expect(asUser(b.admin, 'SELECT app.whatsapp_enqueue($1, $2, NULL, $3)', [other, '41999990002', 'Oi'])).rejects.toSatisfy(hasCode('FA365'));
    await settle(a.branch1);
  });

  it('uma mensagem por número de cada vez, dentro do horário e respeitando o intervalo', async () => {
    const first = await enqueue(a.branch1, '41999990003', 'Primeira');
    const second = await enqueue(a.branch1, '41999990004', 'Segunda');
    await sql("UPDATE whatsapp_message SET next_attempt_at = '2026-03-01' WHERE id = ANY($1)", [[first, second]]);
    // Fora do horário (antes das 08:00 e a partir das 20:00) nada sai.
    expect(mine(await claim(at('07:59')), instance1)).toHaveLength(0);
    expect(mine(await claim(at('20:00')), instance1)).toHaveLength(0);
    const one = mine(await claim(at('10:00:00')), instance1);
    expect(one).toEqual([{ id: first, instance_name: instance1, to_phone: '5541999990003', body: 'Primeira', attachment: null }]);
    expect(await message(first)).toMatchObject({ attempts: 1, status: 'pending' });
    // Antes de 30 segundos da última tentativa, a segunda espera.
    expect(mine(await claim(at('10:00:29')), instance1)).toHaveLength(0);
    expect(await result(first, 'sent', 'ABC123')).toBe('sent');
    expect(await message(first)).toMatchObject({ status: 'sent', external_id: 'ABC123' });
    expect(mine(await claim(at('10:00:30')), instance1).map((r) => r.id)).toEqual([second]);
    // Resultado repetido não muda a mensagem já enviada.
    expect(await result(first, 'retry', null, 'tarde demais')).toBe('sent');
    await settle(a.branch1);
  });

  it('limite por hora e por dia', async () => {
    await save(a.branch1, { hourlyLimit: 2, dailyLimit: 3, intervalSeconds: 5 });
    const ids = [];
    for (let i = 0; i < 5; i += 1) ids.push(await enqueue(a.branch1, `4199999010${i}`));
    await sql("UPDATE whatsapp_message SET next_attempt_at = '2026-03-01' WHERE id = ANY($1)", [ids]);
    const send = async (clock) => {
      const rows = mine(await claim(at(clock)), instance1);
      for (const row of rows) {
        await result(row.id, 'sent', `X${row.id}`);
        await sql('UPDATE whatsapp_message SET sent_at = $2 WHERE id = $1', [row.id, at(clock)]);
      }
      return rows.length;
    };
    expect(await send('10:00')).toBe(1);
    expect(await send('10:01')).toBe(1);
    // Duas na última hora: a terceira espera.
    expect(await send('10:30')).toBe(0);
    expect(await send('11:02')).toBe(1);
    // Três no dia: acabou por hoje, mesmo passada a hora.
    expect(await send('13:00')).toBe(0);
    const row = (await branches(a.admin, at('13:00'))).find((r) => r.branch_id === a.branch1.id);
    expect(row).toMatchObject({ sent_today: 3, sent_hour: 0, pending: 2, hourly_limit: 2 });
    // No dia seguinte volta a sair.
    const next = mine(await claim(at('09:00', '2026-03-11')), instance1);
    expect(next).toHaveLength(1);
    await save(a.branch1);
    await settle(a.branch1);
  });

  it('falhas: número sem WhatsApp não tenta de novo; cinco falhas seguidas pausam o número por uma hora', async () => {
    const invalid = await enqueue(a.branch1, '41999990200');
    expect(await result(invalid, 'invalid')).toBe('failed');
    expect(await message(invalid)).toMatchObject({ status: 'failed', last_error: 'O número não tem WhatsApp' });
    expect((await account(a.branch1)).consecutive_failures).toBe(0);
    const ids = [];
    for (let i = 0; i < 5; i += 1) ids.push(await enqueue(a.branch1, `4199999030${i}`));
    for (const id of ids.slice(0, 4)) expect(await result(id, 'retry', null, 'Tempo esgotado')).toBe('pending');
    expect(await account(a.branch1)).toMatchObject({ consecutive_failures: 4, paused_until: null });
    await result(ids[4], 'retry', null, 'Tempo esgotado');
    const paused = await account(a.branch1);
    expect(paused.consecutive_failures).toBe(5);
    expect(paused.paused_until.getTime()).toBeGreaterThan(Date.now() + 50 * 60_000);
    await sql("UPDATE whatsapp_message SET next_attempt_at = '2026-03-01' WHERE id = ANY($1)", [ids]);
    // Pausado: nada sai, e a tela mostra até quando.
    await sql('UPDATE branch_whatsapp SET paused_until = $2 WHERE branch_id = $1', [a.branch1.id, at('11:00')]);
    expect(mine(await claim(at('10:30')), instance1)).toHaveLength(0);
    expect((await branches(a.admin, at('10:30'))).find((r) => r.branch_id === a.branch1.id).paused_until).not.toBeNull();
    // Passada a pausa, ou retomando na tela, volta; o envio que dá certo zera a contagem.
    expect(mine(await claim(at('11:00')), instance1)).toHaveLength(1);
    await asUser(a.admin, 'SELECT app.whatsapp_resume($1)', [a.branch1.id]);
    expect(await account(a.branch1)).toMatchObject({ consecutive_failures: 0, paused_until: null });
    // A quinta tentativa que falha encerra a mensagem.
    await sql('UPDATE whatsapp_message SET attempts = 5 WHERE id = $1', [ids[1]]);
    expect(await result(ids[1], 'retry', null, 'x'.repeat(400))).toBe('failed');
    expect((await message(ids[1])).last_error).toHaveLength(300);
    await asUser(a.admin, 'SELECT app.whatsapp_resume($1)', [a.branch1.id]);
    await settle(a.branch1);
  });

  it('número da filial caiu: a mensagem volta para a fila sem perder a tentativa e nada sai até reconectar', async () => {
    const id = await enqueue(a.branch1, '41999990400');
    await sql("UPDATE whatsapp_message SET next_attempt_at = '2026-03-01' WHERE id = $1", [id]);
    expect(mine(await claim(at('10:00')), instance1)).toHaveLength(1);
    expect(await result(id, 'disconnected')).toBe('pending');
    expect(await message(id)).toMatchObject({ status: 'pending', attempts: 0, last_attempt_at: null, last_error: 'O número da filial está desconectado' });
    expect((await account(a.branch1)).status).toBe('disconnected');
    await sql("UPDATE whatsapp_message SET next_attempt_at = '2026-03-01' WHERE id = $1", [id]);
    expect(mine(await claim(at('10:05')), instance1)).toHaveLength(0);
    await connect(instance1, 'connecting');
    expect(mine(await claim(at('10:05')), instance1)).toHaveLength(0);
    await connect(instance1);
    expect(mine(await claim(at('10:05')), instance1)).toHaveLength(1);
    // A rotina confere as conexões conhecidas.
    expect((await asWorker('SELECT * FROM app.whatsapp_instances()')).filter((r) => r.instance_name === instance1)).toEqual([{ instance_name: instance1, status: 'connected' }]);
    await settle(a.branch1);
  });

  it('confirmação de entrega e de leitura só anda para a frente', async () => {
    const id = await enqueue(a.branch1, '41999990500');
    await result(id, 'sent', 'KEY500');
    const delivery = async (status, instance = instance1, key = 'KEY500') =>
      (await asWorker('SELECT app.whatsapp_delivery($1, $2, $3) AS ok', [instance, key, status]))[0].ok;
    expect(await delivery('delivered', 'suri-00000000000000000000000000000000')).toBe(false);
    expect(await delivery('delivered', instance1, 'OUTRA')).toBe(false);
    expect(await delivery('delivered')).toBe(true);
    expect(await message(id)).toMatchObject({ status: 'delivered', read_at: null });
    expect(await delivery('read')).toBe(true);
    const read = await message(id);
    expect(read).toMatchObject({ status: 'read' });
    expect(read.delivered_at).not.toBeNull();
    expect(read.read_at).not.toBeNull();
    // Lida não volta para entregue nem vira erro.
    expect(await delivery('delivered')).toBe(false);
    expect(await delivery('error')).toBe(false);
    await expect(delivery('x')).rejects.toSatisfy(hasCode('FA005'));
    // Erro avisado depois do envio: a mensagem fica como não entregue e deixa de contar nos limites.
    const lost = await enqueue(a.branch1, '41999990501');
    await result(lost, 'sent', 'KEY501');
    expect(await delivery('error', instance1, 'KEY501')).toBe(true);
    expect(await message(lost)).toMatchObject({ status: 'failed', sent_at: null, last_error: 'O WhatsApp não entregou a mensagem' });
    await settle(a.branch1);
  });

  it('cancelar: só o que ainda está na fila', async () => {
    const id = await enqueue(a.branch1, '41999990600');
    await asUser(a.admin, 'SELECT app.whatsapp_cancel($1)', [id]);
    expect(await message(id)).toMatchObject({ status: 'canceled' });
    await expect(asUser(a.admin, 'SELECT app.whatsapp_cancel($1)', [id])).rejects.toSatisfy(hasCode('FA371'));
    expect(await result(id, 'sent', 'Z')).toBe('canceled');
  });
});

describe('quem não quer receber', () => {
  it('o número bloqueado não entra na fila e o que estava na fila não sai', async () => {
    const waiting = await enqueue(a.branch1, '41999990700');
    const blockId = (await asUser(a.admin, 'SELECT app.whatsapp_block($1, $2) AS id', ['(41) 99999-0700', 'pediu no balcão']))[0].id;
    expect(await message(waiting)).toMatchObject({ status: 'canceled', last_error: 'O número pediu para não receber mensagens' });
    await expect(enqueue(a.branch1, '5541999990700')).rejects.toSatisfy(hasCode('FA366'));
    // Bloquear de novo devolve o mesmo registro.
    expect((await asUser(a.admin, 'SELECT app.whatsapp_block($1, NULL) AS id', ['41999990700']))[0].id).toBe(blockId);
    const list = (await asUser(a.admin, 'SELECT app.whatsapp_blocked() AS l'))[0].l;
    expect(list.filter((row) => row.phone === '5541999990700')).toMatchObject([{ id: blockId, reason: 'PEDIU NO BALCÃO' }]);
    await expect(asUser(a.admin, 'SELECT app.whatsapp_block($1, NULL)', ['123'])).rejects.toSatisfy(hasCode('FA367'));
    // O bloqueio é do grupo: o outro grupo envia para o mesmo número e não vê a lista deste.
    expect((await asUser(b.admin, 'SELECT app.whatsapp_blocked() AS l'))[0].l).toEqual([]);
    await expect(asUser(b.admin, 'SELECT app.whatsapp_unblock($1)', [blockId])).rejects.toSatisfy(hasCode('FA006'));
    // Bloqueio que entrou por fora (com a mensagem já na fila) é conferido de novo na hora de enviar.
    const late = await enqueue(a.branch1, '41999990701');
    await sql("INSERT INTO whatsapp_blocked_number (economic_group_id, phone) VALUES ($1, '5541999990701')", [a.group.id]);
    await sql("UPDATE whatsapp_message SET next_attempt_at = '2026-03-01' WHERE id = $1", [late]);
    expect(mine(await claim(at('10:00')), instance1)).toHaveLength(0);
    expect((await message(late)).status).toBe('canceled');
    await asUser(a.admin, 'SELECT app.whatsapp_unblock($1)', [blockId]);
    expect(await enqueue(a.branch1, '41999990700')).toEqual(expect.any(String));
    await settle(a.branch1);
  });
});

describe('tela e permissões', () => {
  it('a lista do período mostra o telefone mascarado, com filtro de filial e de situação', async () => {
    const id = await enqueue(a.branch1, '41999990800', 'Mensagem da lista', 'joão');
    const today = (await sql("SELECT app.routine_day(now())::text AS d"))[0].d;
    const list = async (branch = null, status = null, user = a.admin) =>
      (await asUser(user, 'SELECT app.whatsapp_messages($1, $1, $2, $3) AS l', [today, branch, status]))[0].l;
    const row = (await list()).find((m) => m.id === id);
    expect(row).toMatchObject({ to_phone: '5541*****0800', to_name: 'JOÃO', body: 'Mensagem da lista', status: 'pending', kind: 'test', attempts: 0 });
    expect(row).not.toHaveProperty('external_id');
    expect((await list(a.branch2.id)).map((m) => m.id)).not.toContain(id);
    expect((await list(a.branch1.id, 'pending')).map((m) => m.id)).toContain(id);
    expect((await list(null, 'read')).map((m) => m.id)).not.toContain(id);
    await expect(list(null, 'x')).rejects.toSatisfy(hasCode('FA005'));
    expect((await list(null, null, b.admin)).map((m) => m.id)).not.toContain(id);
    await settle(a.branch1);
  });

  it('só quem tem whatsapp.manage na filial mexe; a rotina não aceita usuário; as tabelas seguem as filiais permitidas', async () => {
    await expect(asUser(plain, 'SELECT app.whatsapp_branches()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(prepare(a.branch1, plain)).rejects.toSatisfy(hasCode('FA002'));
    await expect(save(a.branch1, {}, plain)).rejects.toSatisfy(hasCode('FA002'));
    await expect(enqueue(a.branch1, '41999990900', 'Oi', null, plain)).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(plain, 'SELECT app.whatsapp_resume($1)', [a.branch1.id])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(plain, 'SELECT app.whatsapp_block($1, NULL)', ['41999990900'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(plain, 'SELECT app.whatsapp_blocked()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(plain, 'SELECT app.whatsapp_messages(NULL, NULL)')).rejects.toSatisfy(hasCode('FA002'));
    const id = await enqueue(a.branch1, '41999990901');
    await expect(asUser(plain, 'SELECT app.whatsapp_cancel($1)', [id])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(b.admin, 'SELECT app.whatsapp_cancel($1)', [id])).rejects.toSatisfy(hasCode('FA006'));
    await expect(prepare(a.branch1, b.admin)).rejects.toSatisfy(hasCode('FA006'));
    // Funções da rotina chamadas por uma pessoa.
    await expect(asUser(a.admin, 'SELECT * FROM app.whatsapp_claim()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.whatsapp_result($1, $2)', [id, 'sent'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.whatsapp_connection($1, $2)', [instance1, 'close'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.whatsapp_delivery($1, $2, $3)', [instance1, 'K', 'read'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT * FROM app.whatsapp_instances()')).rejects.toSatisfy(hasCode('FA002'));
    await expect(result(id, 'outro')).rejects.toSatisfy(hasCode('FA005'));
    // Leitura direta: o administrador vê as suas; quem não tem a permissão e o outro grupo, nada.
    expect((await asUser(a.admin, 'SELECT id FROM v_whatsapp_message WHERE id = $1', [id]))).toHaveLength(1);
    expect((await asUser(plain, 'SELECT id FROM v_whatsapp_message'))).toHaveLength(0);
    expect((await asUser(plain, 'SELECT id FROM v_branch_whatsapp'))).toHaveLength(0);
    expect((await asUser(b.admin, 'SELECT id FROM v_whatsapp_message WHERE id = $1', [id]))).toHaveLength(0);
    expect((await asUser(b.admin, 'SELECT id FROM v_branch_whatsapp WHERE branch_id = $1', [a.branch1.id]))).toHaveLength(0);
    expect((await asUser(b.admin, 'SELECT id FROM v_whatsapp_blocked_number'))).toHaveLength(0);
    await settle(a.branch1);
  });

  it('a mensagem não muda de destino nem de texto depois de criada; a rotina aparece em Plataforma › Rotinas', async () => {
    const id = await enqueue(a.branch1, '41999990950');
    await expect(sql("UPDATE whatsapp_message SET to_phone = '5541999990951' WHERE id = $1", [id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(sql("UPDATE whatsapp_message SET body = 'Outro texto' WHERE id = $1", [id])).rejects.toSatisfy(hasCode('FA104'));
    await expect(sql("UPDATE whatsapp_message SET status = 'sent' WHERE id = $1", [id])).rejects.toSatisfy(hasCode('FA372'));
    expect(await sql("SELECT kind FROM routine WHERE code = 'whatsapp'")).toEqual([{ kind: 'continuous' }]);
    await settle(a.branch1);
  });
});
