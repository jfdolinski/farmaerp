import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Chamadas de áudio e vídeo do suporte: de um para um, só com a conversa em atendimento.

let a;
let ana; // a pessoa da conversa
let agent; // o atendente dela
let otherAgent;
let outsider; // outra pessoa com a permissão, sem relação com a conversa
let conversationId;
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
const as = (user, sql, params) => run((c) => setUser(c, user.id), sql, params).then((rows) => rows[0]?.r);
const worker = (sql, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'push', true)"), sql, params).then((rows) => rows[0]?.r);
const v7 = async () => (await ownerPool.query('SELECT uuidv7() AS id')).rows[0].id;

const say = async (user, body) => as(user, 'SELECT app.send_support_message($1, $2, $3, NULL, NULL, NULL, NULL) AS r', [await v7(), 'text', body]);
const userCalls = async (kind = 'audio', id) => as(ana, 'SELECT app.start_support_call($1, NULL, $2) AS r', [id ?? (await v7()), kind]);
const agentCalls = async (kind = 'audio', id, who = agent) =>
  as(who, 'SELECT app.start_support_call($1, $2, $3) AS r', [id ?? (await v7()), conversationId, kind]);
const current = (user, platform) => as(user, 'SELECT app.support_call_current($1) AS r', [platform]);
const state = (user, platform, id, after = null) => as(user, 'SELECT app.support_call_state($1, $2, $3) AS r', [id, platform, after]);
const answer = (user, platform, id, accept) => as(user, 'SELECT app.answer_support_call($1, $2, $3) AS r', [id, platform, accept]);
const signal = (user, platform, id, kind, payload) => as(user, 'SELECT app.send_support_call_signal($1, $2, $3, $4) AS r', [id, platform, kind, payload]);
const end = (user, platform, id) => as(user, 'SELECT app.end_support_call($1, $2) AS r', [id, platform]);
const lastMessage = async () =>
  (await ownerPool.query('SELECT * FROM support_message WHERE conversation_id = $1 ORDER BY seq DESC LIMIT 1', [conversationId])).rows[0];
const conversation = async () => (await ownerPool.query('SELECT * FROM support_conversation WHERE id = $1', [conversationId])).rows[0];
/** Faz o tempo passar para uma chamada (as datas não mudam pelas funções). */
async function age(id, columns) {
  await ownerPool.query('ALTER TABLE support_call DISABLE TRIGGER block_immutable_columns');
  try {
    const sets = Object.entries(columns).map(([column, interval]) => `${column} = now() - interval '${interval}'`).join(', ');
    await ownerPool.query(`UPDATE support_call SET ${sets} WHERE id = $1`, [id]);
  } finally {
    await ownerPool.query('ALTER TABLE support_call ENABLE TRIGGER block_immutable_columns');
  }
}

beforeAll(async () => {
  ({ a } = await createFixtures());
  const role = (await ownerPool.query(`INSERT INTO role (economic_group_id, name) VALUES ($1, 'Fala com o suporte') RETURNING id`, [a.group.id])).rows[0];
  await ownerPool.query(`INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'support.chat'`, [role.id]);
  const person = async (name) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [user.id, role.id]);
    return user;
  };
  ana = await person(`Ana chamada ${tag()}`);
  outsider = await person(`Bia chamada ${tag()}`);
  agent = a.admin;
  otherAgent = a.secondAdmin;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1), ($2)', [agent.id, otherAgent.id]);
  await say(ana, 'Preciso de ajuda com o caixa.');
  conversationId = (await ownerPool.query('SELECT id FROM support_conversation WHERE user_id = $1', [ana.id])).rows[0].id;
});

afterAll(closePools);

describe('chamadas do suporte', () => {
  it('só há chamada com a conversa em atendimento, e só o atendente dela liga', async () => {
    await expect(userCalls()).rejects.toSatisfy(hasCode('FA246'));
    await expect(agentCalls()).rejects.toSatisfy(hasCode('FA246'));
    await expect(as(outsider, 'SELECT app.start_support_call($1, NULL, $2) AS r', [await v7(), 'audio'])).rejects.toSatisfy(hasCode('FA246'));
    await as(agent, 'SELECT app.take_support_conversation($1) AS r', [conversationId]);
    await expect(agentCalls('audio', undefined, otherAgent)).rejects.toSatisfy(hasCode('FA246'));
    await expect(agentCalls('audio', undefined, ana)).rejects.toSatisfy(hasCode('FA002'));
    await expect(agentCalls('fax')).rejects.toSatisfy(hasCode('FA005'));
    expect(await current(ana, false)).toBeNull();
    expect(await current(agent, true)).toBeNull();
    // Quem não fala com o suporte, ou não é da plataforma, não consulta chamada.
    await expect(current(a.oneBranchUser, false)).rejects.toSatisfy(hasCode('FA002'));
    await expect(current(ana, true)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('a pessoa liga, o atendente atende, os dois trocam os recados de conexão e a chamada fica na conversa', async () => {
    const id = await v7();
    const call = await userCalls('video', id);
    expect(call).toMatchObject({ id, kind: 'video', status: 'ringing', fromSupport: false, userName: ana.name, agentName: agent.name });
    // Pedido repetido devolve a mesma chamada; outra chamada na mesma conversa não entra.
    expect((await userCalls('video', id)).id).toBe(id);
    await expect(userCalls('audio')).rejects.toSatisfy(hasCode('FA247'));
    await expect(agentCalls('audio')).rejects.toSatisfy(hasCode('FA247'));

    expect(await current(agent, true)).toMatchObject({ id, status: 'ringing' });
    expect(await current(ana, false)).toMatchObject({ id, status: 'ringing' });
    // Tocando ainda não há troca de recados; quem ligou não atende a própria chamada.
    await expect(signal(ana, false, id, 'offer', 'v=0')).rejects.toSatisfy(hasCode('FA248'));
    await expect(answer(ana, false, id, true)).rejects.toSatisfy(hasCode('FA002'));
    // Quem não é da chamada não a vê.
    await expect(state(outsider, false, id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(state(otherAgent, true, id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(answer(otherAgent, true, id, true)).rejects.toSatisfy(hasCode('FA006'));

    expect(await answer(agent, true, id, true)).toMatchObject({ status: 'active' });
    await expect(answer(agent, true, id, true)).rejects.toSatisfy(hasCode('FA248'));
    const offer = await signal(ana, false, id, 'offer', 'v=0 oferta');
    await signal(ana, false, id, 'candidate', '{"candidate":"a"}');
    const forAgent = await state(agent, true, id);
    expect(forAgent.call.status).toBe('active');
    expect(forAgent.signals.map((s) => [s.kind, s.payload])).toEqual([['offer', 'v=0 oferta'], ['candidate', '{"candidate":"a"}']]);
    // Cada lado só recebe o que o outro deixou, e só o que ainda não viu.
    expect((await state(ana, false, id)).signals).toEqual([]);
    expect((await state(agent, true, id, offer)).signals.map((s) => s.kind)).toEqual(['candidate']);
    await signal(agent, true, id, 'answer', 'v=0 resposta');
    expect((await state(ana, false, id)).signals.map((s) => [s.kind, s.payload])).toEqual([['answer', 'v=0 resposta']]);
    await expect(signal(agent, true, id, 'fofoca', 'x')).rejects.toSatisfy(hasCode('FA005'));
    await expect(signal(agent, true, id, 'candidate', 'x'.repeat(20001))).rejects.toSatisfy(hasCode('FA005'));

    await age(id, { answered_at: '125 seconds' });
    expect(await end(agent, true, id)).toMatchObject({ status: 'ended' });
    // Desligar de novo (o outro lado, ao mesmo tempo) não muda nada.
    expect(await end(ana, false, id)).toMatchObject({ status: 'ended' });
    expect(await current(ana, false)).toBeNull();
    await expect(signal(ana, false, id, 'candidate', 'x')).rejects.toSatisfy(hasCode('FA248'));

    const logged = await lastMessage();
    expect(logged).toMatchObject({ kind: 'text', from_support: false, author_id: ana.id, body: '🎥 Chamada de vídeo · 2:05' });
    expect((await conversation()).last_seq).toBe(logged.seq);
    // Os recados de conexão não ficam guardados depois da chamada.
    const { rows } = await ownerPool.query('SELECT payload FROM support_call_signal WHERE call_id = $1', [id]);
    expect(rows).toHaveLength(3);
    expect(rows.every((row) => row.payload === '')).toBe(true);
    expect((await state(agent, true, id)).signals).toEqual([]);
  });

  it('o atendente liga; a pessoa recusa, e a linha da conversa conta como mensagem nova para ela', async () => {
    await as(ana, 'SELECT app.support_chat(NULL, true) AS r');
    const call = await agentCalls('audio');
    expect(call).toMatchObject({ status: 'ringing', fromSupport: true });
    expect(await current(ana, false)).toMatchObject({ id: call.id });
    expect(await answer(ana, false, call.id, false)).toMatchObject({ status: 'declined' });
    expect(await lastMessage()).toMatchObject({ from_support: true, author_id: agent.id, body: '📞 Chamada de áudio recusada' });
    expect(await as(ana, 'SELECT app.support_chat_unread() AS r')).toBe(1);
  });

  it('quem ligou desiste antes de atenderem: fica como não atendida', async () => {
    const call = await agentCalls('video');
    expect(await end(agent, true, call.id)).toMatchObject({ status: 'canceled' });
    expect((await lastMessage()).body).toBe('🎥 Chamada de vídeo não atendida');
    // Quem foi chamado desligando enquanto toca é recusa.
    const second = await userCalls('audio');
    expect(await end(agent, true, second.id)).toMatchObject({ status: 'declined' });
  });

  it('toca 45 segundos; sem resposta, vira não atendida e libera a conversa para outra chamada', async () => {
    const call = await userCalls('audio');
    await age(call.id, { started_at: '46 seconds' });
    expect(await current(agent, true)).toBeNull();
    expect((await state(ana, false, call.id)).call.status).toBe('missed');
    await expect(answer(agent, true, call.id, true)).rejects.toSatisfy(hasCode('FA248'));
    expect((await lastMessage()).body).toBe('📞 Chamada de áudio não atendida');
    const next = await userCalls('audio');
    expect(next.status).toBe('ringing');
    await end(ana, false, next.id);
  });

  it('um lado some por 30 segundos e a chamada é encerrada; consultar mantém a chamada viva', async () => {
    const call = await agentCalls('audio');
    await answer(ana, false, call.id, true);
    await age(call.id, { user_seen_at: '20 seconds', agent_seen_at: '20 seconds' });
    expect((await state(ana, false, call.id)).call.status).toBe('active');
    const { rows: [seen] } = await ownerPool.query(`SELECT user_seen_at > now() - interval '2 seconds' AS fresh FROM support_call WHERE id = $1`, [call.id]);
    expect(seen.fresh).toBe(true);
    // Só a tela da chamada conta como presença: a consulta "há chamada?" não a mantém viva.
    await age(call.id, { user_seen_at: '20 seconds', agent_seen_at: '20 seconds' });
    expect(await current(agent, true)).toMatchObject({ id: call.id, status: 'active' });
    const { rows: [idle] } = await ownerPool.query(`SELECT agent_seen_at < now() - interval '15 seconds' AS stale FROM support_call WHERE id = $1`, [call.id]);
    expect(idle.stale).toBe(true);
    await age(call.id, { agent_seen_at: '31 seconds' });
    expect((await state(ana, false, call.id)).call.status).toBe('ended');
  });

  it('a conversa saiu do atendente: a chamada termina', async () => {
    const call = await userCalls('audio');
    await as(agent, 'SELECT app.release_support_conversation($1) AS r', [conversationId]);
    expect((await state(ana, false, call.id)).call.status).toBe('missed');
    await as(agent, 'SELECT app.take_support_conversation($1) AS r', [conversationId]);
    const active = await userCalls('audio');
    await answer(agent, true, active.id, true);
    await as(agent, 'SELECT app.close_support_conversation($1) AS r', [conversationId]);
    expect((await state(ana, false, active.id)).call.status).toBe('ended');
    // A linha da chamada não reabre a conversa encerrada.
    expect((await conversation()).status).toBe('closed');
    await say(ana, 'Voltei.');
    await as(agent, 'SELECT app.take_support_conversation($1) AS r', [conversationId]);
  });

  it('a chamada do suporte avisa o celular da pessoa só enquanto toca', async () => {
    const tokenHash = createHash('sha256').update(randomBytes(16)).digest('hex');
    await ownerPool.query('INSERT INTO user_session (user_id, token_hash, long_lived) VALUES ($1, $2, true)', [ana.id, tokenHash]);
    await as(ana, 'SELECT app.register_push_device($1, $2) AS r', [tokenHash, `endereco-de-aviso-${randomBytes(24).toString('hex')}`]);
    await ownerPool.query(`UPDATE push_notification SET status = 'skipped', finished_at = now() WHERE status = 'pending'`);

    const call = await agentCalls('video');
    const claimed = (await worker('SELECT app.claim_push_notifications(50) AS r')).filter((n) => n.kind === 'support_call');
    expect(claimed).toHaveLength(1);
    await worker('SELECT app.finish_push_notification($1, true, false, NULL) AS r', [claimed[0].id]);
    await end(agent, true, call.id);

    // A pessoa ligando não avisa ninguém pelo celular; chamada que parou de tocar não é avisada.
    await ownerPool.query(`UPDATE push_notification SET status = 'skipped', finished_at = now() WHERE status = 'pending'`);
    const mine = await userCalls('audio');
    await end(ana, false, mine.id);
    const late = await agentCalls('audio');
    await end(agent, true, late.id);
    const after = (await worker('SELECT app.claim_push_notifications(50) AS r')).filter((n) => n.kind === 'support_call');
    expect(after).toEqual([]);
    const { rows } = await ownerPool.query(`SELECT status FROM push_notification WHERE kind = 'support_call' AND reference_id = $1`, [late.id]);
    expect(rows).toEqual([{ status: 'skipped' }]);
  });

  it('as tabelas não são lidas direto pela aplicação', async () => {
    await expect(run((c) => setUser(c, ana.id), 'SELECT count(*) FROM support_call')).rejects.toThrow();
    await expect(run((c) => setUser(c, ana.id), 'SELECT count(*) FROM support_call_signal')).rejects.toThrow();
  });
});
