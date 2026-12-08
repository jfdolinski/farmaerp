import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Aviso com o app fechado: o aparelho registra o endereço preso à sessão; mensagem do suporte e
// pedido de liberação entram na fila por gatilho; a rotina da API pega, envia e registra o resultado.

let a;
let ana; // funcionária com a permissão do chat
let agent;
let operator;
let manager;
let managerElsewhere;
const tag = () => randomBytes(4).toString('hex');
const hash = () => createHash('sha256').update(randomBytes(16)).digest('hex');
const address = () => `endereco-de-aviso-${randomBytes(24).toString('hex')}`;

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
const as = (user, sql, params) => run((c) => setUser(c, user.id), sql, params).then((rows) => rows[0]?.r);
const worker = (sql, params, name = 'push') =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [name]), sql, params).then((rows) => rows[0]?.r);
const v7 = async () => (await ownerPool.query('SELECT uuidv7() AS id')).rows[0].id;

/** Abre uma sessão do app para a pessoa e devolve o hash do token. */
async function session(user, extra = {}) {
  const tokenHash = hash();
  await ownerPool.query(
    `INSERT INTO user_session (user_id, token_hash, long_lived, last_seen_at) VALUES ($1, $2, $3, now() - $4::interval)`,
    [user.id, tokenHash, extra.longLived ?? true, extra.idle ?? '0 seconds']);
  return tokenHash;
}
const register = (user, tokenHash, token) => as(user, 'SELECT app.register_push_device($1, $2) AS r', [tokenHash, token]);
const unregister = (user, tokenHash) => as(user, 'SELECT app.unregister_push_device($1) AS r', [tokenHash]);
const devicesOf = async (user) =>
  (await ownerPool.query('SELECT token FROM push_device WHERE user_id = $1 AND disabled_at IS NULL AND deleted_at IS NULL ORDER BY created_at', [user.id]))
    .rows.map((row) => row.token);
const noticesOf = async (user, kind) =>
  (await ownerPool.query('SELECT * FROM push_notification WHERE user_id = $1 AND kind = $2 ORDER BY created_at, id', [user.id, kind])).rows;
/** Tira da frente o que sobrou dos outros testes, para cada um olhar só os seus avisos. */
const clear = () => ownerPool.query(`UPDATE push_notification SET status = 'skipped', finished_at = now() WHERE status = 'pending'`);
const claim = (limit = 50) => worker('SELECT app.claim_push_notifications($1) AS r', [limit]);
const finish = (id, sent, retry, invalid = []) =>
  worker('SELECT app.finish_push_notification($1, $2, $3, $4::uuid[]) AS r', [id, sent, retry, invalid]);
const due = (id) => ownerPool.query(`UPDATE push_notification SET next_attempt_at = now() - interval '1 second' WHERE id = $1`, [id]);

const say = async (user, body) =>
  as(user, 'SELECT app.send_support_message($1, $2, $3, NULL, NULL, NULL, NULL) AS r', [await v7(), 'text', body]);
const conversationOf = async (user) =>
  (await ownerPool.query('SELECT * FROM support_conversation WHERE user_id = $1 AND deleted_at IS NULL', [user.id])).rows[0];
const reply = async (body) =>
  as(agent, 'SELECT app.reply_support_message($1, $2, $3, $4, NULL, NULL, NULL, NULL) AS r', [(await conversationOf(ana)).id, await v7(), 'text', body]);
const askRelease = async () =>
  (await run((c) => setTerminal(c, a.terminal1.id), 'SELECT app.pdv_release_request($1::jsonb) AS r', [JSON.stringify({
    operatorId: operator.id, permission: 'sales.zero_stock_release', description: 'Venda sem estoque de produto de teste',
  })]))[0].r;

beforeAll(async () => {
  ({ a } = await createFixtures());
  agent = a.secondAdmin;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [agent.id]);
  const role = (await ownerPool.query(
    `INSERT INTO role (economic_group_id, name) VALUES ($1, 'Fala com o suporte') RETURNING id`, [a.group.id])).rows[0];
  await ownerPool.query(`INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'support.chat'`, [role.id]);

  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, roleName, branch) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(roleName), branch.id]);
    return user;
  };
  // Nome próprio: a fila do suporte é da plataforma inteira, e outros testes a consultam pelo nome.
  ana = await person(`Ana aviso ${tag()}`, 'Operador de caixa', a.branch1);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [ana.id, role.id]);
  operator = await person(`Operador aviso ${tag()}`, 'Operador de caixa', a.branch1);
  manager = await person(`Gerente aviso ${tag()}`, 'Gerente', a.branch1);
  managerElsewhere = await person(`Gerente de outra filial ${tag()}`, 'Gerente', a.branch2);

  await say(ana, 'Bom dia, preciso de ajuda.');
  await as(agent, 'SELECT app.take_support_conversation($1) AS r', [(await conversationOf(ana)).id]);
});

afterAll(closePools);

describe('endereço de aviso do aparelho', () => {
  it('fica preso à sessão; repetir não duplica; sair do app desliga', async () => {
    const mine = await session(ana);
    const token = address();
    await register(ana, mine, token);
    await register(ana, mine, token);
    expect(await devicesOf(ana)).toEqual([token]);
    // O serviço de mensagens trocou o endereço do aparelho: vale só o novo.
    const renewed = address();
    await register(ana, mine, renewed);
    expect(await devicesOf(ana)).toEqual([renewed]);
    await unregister(ana, mine);
    expect(await devicesOf(ana)).toEqual([]);
  });

  it('o mesmo aparelho com outra pessoa passa a avisar só a nova', async () => {
    const token = address();
    await register(ana, await session(ana), token);
    await register(manager, await session(manager), token);
    expect(await devicesOf(ana)).toEqual([]);
    expect(await devicesOf(manager)).toEqual([token]);
    await unregister(manager, (await ownerPool.query('SELECT s.token_hash FROM push_device d JOIN user_session s ON s.id = d.session_id WHERE d.token = $1 AND d.disabled_at IS NULL', [token])).rows[0].token_hash);
  });

  it('recusa sessão de outra pessoa, sessão revogada e endereço inválido', async () => {
    const mine = await session(ana);
    await expect(register(manager, mine, address())).rejects.toSatisfy(hasCode('FA002'));
    await expect(register(ana, hash(), address())).rejects.toSatisfy(hasCode('FA002'));
    await expect(register(ana, mine, 'curto')).rejects.toSatisfy(hasCode('FA005'));
    await expect(register(ana, mine, null)).rejects.toSatisfy(hasCode('FA005'));
    await ownerPool.query('UPDATE user_session SET revoked_at = now() WHERE token_hash = $1', [mine]);
    await expect(register(ana, mine, address())).rejects.toSatisfy(hasCode('FA002'));
    // Sair pela sessão de outra pessoa não desliga o aparelho dela.
    const other = await session(manager);
    const token = address();
    await register(manager, other, token);
    await unregister(ana, other);
    expect(await devicesOf(manager)).toEqual([token]);
    await unregister(manager, other);
  });

  it('as tabelas não são lidas nem alteradas direto pela aplicação', async () => {
    await register(ana, await session(ana), address());
    await expect(run((c) => setUser(c, ana.id), 'SELECT count(*) FROM v_push_device')).rejects.toThrow();
    await expect(run((c) => setUser(c, ana.id), 'SELECT count(*) FROM v_push_notification')).rejects.toThrow();
    await expect(run((c) => setUser(c, ana.id), 'SELECT count(*) FROM push_device')).rejects.toThrow();
    await expect(run((c) => setUser(c, ana.id), `INSERT INTO push_device (economic_group_id, user_id, session_id, token) SELECT economic_group_id, user_id, session_id, token || 'x' FROM push_device LIMIT 1`))
      .rejects.toThrow();
    await expect(run((c) => setUser(c, ana.id), `UPDATE push_notification SET status = 'sent', finished_at = now()`)).rejects.toThrow();
  });
});

describe('aviso de mensagem do suporte', () => {
  it('sem aparelho registrado não entra nada na fila', async () => {
    await ownerPool.query('UPDATE push_device SET disabled_at = now() WHERE user_id = $1 AND disabled_at IS NULL', [ana.id]);
    await clear();
    await reply('Olá, em que posso ajudar?');
    expect((await noticesOf(ana, 'support_message')).filter((n) => n.status === 'pending')).toEqual([]);
  });

  it('várias respostas seguidas viram um aviso só; mensagem da própria pessoa não avisa', async () => {
    await clear();
    const token = address();
    await register(ana, await session(ana), token);
    await say(ana, 'Ainda estou com dúvida.');
    await reply('Primeira resposta.');
    await reply('Segunda resposta.');
    const pending = (await noticesOf(ana, 'support_message')).filter((n) => n.status === 'pending');
    expect(pending).toHaveLength(1);
    expect((await noticesOf(agent, 'support_message'))).toEqual([]);

    const claimed = await claim();
    expect(claimed).toHaveLength(1);
    expect(claimed[0]).toMatchObject({ id: pending[0].id, kind: 'support_message' });
    expect(claimed[0].devices.map((d) => d.token)).toEqual([token]);
    // O aviso não leva o conteúdo da mensagem.
    expect(JSON.stringify(claimed[0])).not.toContain('resposta');
    // Pego, só volta a ser oferecido depois do intervalo.
    expect(await claim()).toEqual([]);
    await finish(claimed[0].id, true, false);
    const done = (await noticesOf(ana, 'support_message')).find((n) => n.id === pending[0].id);
    expect(done).toMatchObject({ status: 'sent', attempts: 1 });
    expect(done.finished_at).not.toBeNull();
    // Depois de enviado, a próxima resposta gera outro aviso.
    await reply('Terceira resposta.');
    expect((await noticesOf(ana, 'support_message')).filter((n) => n.status === 'pending')).toHaveLength(1);
  });

  it('quem já leu a mensagem não recebe o aviso', async () => {
    await clear();
    await reply('Resposta lida na hora.');
    await as(ana, 'SELECT app.support_chat(NULL, true) AS r');
    expect(await claim()).toEqual([]);
    expect((await noticesOf(ana, 'support_message')).at(-1).status).toBe('skipped');
    // Responder na conversa também conta como lido.
    await reply('Resposta seguida de outra mensagem da pessoa.');
    await say(ana, 'Obrigada!');
    expect(await claim()).toEqual([]);
    expect((await noticesOf(ana, 'support_message')).at(-1).status).toBe('skipped');
  });

  it('sessão vencida, revogada ou pessoa sem a permissão: o aviso é dispensado', async () => {
    await clear();
    await ownerPool.query('UPDATE push_device SET disabled_at = now() WHERE user_id = $1 AND disabled_at IS NULL', [ana.id]);
    const mine = await session(ana);
    await register(ana, mine, address());
    await reply('Vai ficar sem entrega.');
    await ownerPool.query('UPDATE user_session SET revoked_at = now() WHERE token_hash = $1', [mine]);
    expect(await claim()).toEqual([]);
    expect((await noticesOf(ana, 'support_message')).at(-1).status).toBe('skipped');

    // Sessão curta parada há mais de 8 horas não recebe.
    const stale = await session(ana, { longLived: false, idle: '9 hours' });
    await register(ana, stale, address());
    await reply('Sessão parada.');
    expect((await noticesOf(ana, 'support_message')).filter((n) => n.status === 'pending')).toEqual([]);

    // Perdeu a permissão entre o aviso entrar na fila e a rotina passar.
    await register(ana, await session(ana), address());
    await reply('Sem permissão na hora do envio.');
    await ownerPool.query(`UPDATE user_role SET deleted_at = now() WHERE user_id = $1 AND role_id IN (SELECT id FROM role WHERE name = 'Fala com o suporte')`, [ana.id]);
    try {
      expect(await claim()).toEqual([]);
      expect((await noticesOf(ana, 'support_message')).at(-1).status).toBe('skipped');
    } finally {
      await ownerPool.query(`UPDATE user_role SET deleted_at = NULL WHERE user_id = $1 AND role_id IN (SELECT id FROM role WHERE name = 'Fala com o suporte')`, [ana.id]);
    }
  });
});

describe('aviso de pedido de liberação', () => {
  it('avisa quem pode responder naquela filial, e não quem pediu nem quem é de outra filial', async () => {
    await clear();
    const token = address();
    await register(manager, await session(manager), token);
    await register(managerElsewhere, await session(managerElsewhere), address());
    await register(operator, await session(operator), address());
    const asked = await askRelease();

    expect((await noticesOf(manager, 'release_request')).filter((n) => n.status === 'pending').map((n) => n.reference_id)).toEqual([asked.id]);
    expect(await noticesOf(managerElsewhere, 'release_request')).toEqual([]);
    expect(await noticesOf(operator, 'release_request')).toEqual([]);

    const claimed = (await claim()).filter((n) => n.kind === 'release_request');
    expect(claimed).toHaveLength(1);
    expect(claimed[0].devices.map((d) => d.token)).toEqual([token]);
    await finish(claimed[0].id, true, false);
  });

  it('pedido já respondido não avisa mais', async () => {
    await clear();
    const asked = await askRelease();
    await as(manager, 'SELECT app.answer_release_request($1, $2, $3) AS r', [asked.id, false, 'Não autorizado']);
    expect(await claim()).toEqual([]);
    expect((await noticesOf(manager, 'release_request')).at(-1).status).toBe('skipped');
  });
});

describe('rotina dos avisos', () => {
  it('só a rotina pega e encerra avisos', async () => {
    await expect(as(ana, 'SELECT app.claim_push_notifications(10) AS r')).rejects.toSatisfy(hasCode('FA002'));
    await expect(as(ana, 'SELECT app.finish_push_notification($1, true, false, NULL) AS r', [await v7()])).rejects.toSatisfy(hasCode('FA002'));
    await expect(worker('SELECT app.claim_push_notifications(10) AS r', [], 'support')).rejects.toSatisfy(hasCode('FA002'));
  });

  it('tenta de novo até 5 vezes e depois dá o aviso como falho', async () => {
    await clear();
    await askRelease();
    let id;
    for (let attempt = 1; attempt <= 5; attempt += 1) {
      const claimed = await claim();
      expect(claimed).toHaveLength(1);
      id = claimed[0].id;
      await finish(id, false, true);
      const { rows: [row] } = await ownerPool.query('SELECT status, attempts, finished_at FROM push_notification WHERE id = $1', [id]);
      expect(row.attempts).toBe(attempt);
      expect(row.status).toBe(attempt < 5 ? 'pending' : 'failed');
      expect(row.finished_at === null).toBe(attempt < 5);
      await due(id);
    }
    expect(await claim()).toEqual([]);
  });

  it('endereço recusado pelo serviço de mensagens sai de uso', async () => {
    await clear();
    await askRelease();
    const [claimed] = await claim();
    await finish(claimed.id, false, false, claimed.devices.map((d) => d.id));
    expect(await devicesOf(manager)).toEqual([]);
    expect((await ownerPool.query('SELECT status FROM push_notification WHERE id = $1', [claimed.id])).rows[0].status).toBe('skipped');
    // Sem aparelho, o próximo pedido nem entra na fila.
    await askRelease();
    expect((await noticesOf(manager, 'release_request')).filter((n) => n.status === 'pending')).toEqual([]);
  });
});

describe('aviso de nova tarefa', () => {
  it('avisa quem tem o perfil da tarefa na filial; iniciada por alguém, o aviso que sobrou é dispensado', async () => {
    await clear();
    const managerRole = (await ownerPool.query(`SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Gerente'`, [a.group.id])).rows[0].id;
    const colleague = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Gerente colega ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [colleague.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [colleague.id, managerRole, a.branch1.id]);
    for (const user of [manager, colleague, managerElsewhere, operator]) await register(user, await session(user), address());

    const routineId = await as(a.admin, 'SELECT app.save_task_routine(NULL, $1::jsonb) AS r', [JSON.stringify({
      title: 'Abrir a loja', roles: [managerRole], branches: [a.branch1.id], frequencyUnit: 'day', frequencyInterval: 1, startTime: '08:00',
      weekdays: [], startsOn: '2026-01-05', startTolerance: 30, duration: 20, points: 10, items: [],
    })]);
    await ownerPool.query(`UPDATE task_routine SET next_run_at = now() - interval '1 minute' WHERE id = $1`, [routineId]);
    expect(await worker('SELECT app.generate_tasks() AS r', [], 'tasks')).toBeGreaterThanOrEqual(1);
    const task = (await ownerPool.query('SELECT id FROM task WHERE routine_id = $1', [routineId])).rows[0];

    // Só quem tem o perfil naquela filial: o gerente de outra filial e o operador não recebem.
    for (const user of [manager, colleague]) {
      expect((await noticesOf(user, 'task')).filter((n) => n.status === 'pending')).toMatchObject([{ reference_id: task.id }]);
    }
    for (const user of [managerElsewhere, operator]) expect(await noticesOf(user, 'task')).toEqual([]);

    // O gerente inicia: o aviso do colega não faz mais sentido e não é enviado.
    await as(manager, 'SELECT app.start_task($1) AS r', [task.id]);
    const claimed = await claim();
    expect(JSON.stringify(claimed)).not.toContain(task.id);
    expect((await noticesOf(colleague, 'task')).map((n) => n.status)).toEqual(['skipped']);
    await ownerPool.query('UPDATE task_routine SET is_active = false WHERE id = $1', [routineId]);
  });
});
