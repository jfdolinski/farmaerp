import { randomUUID } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Chat de suporte: quem tem a permissão conversa pelo Suri Equipe; só a plataforma atende, por fila.

let a;
let b;
let ana; // funcionária com a permissão
let bia; // outra funcionária com a permissão (outro grupo)
let agent1;
let agent2;
const SHA = 'a'.repeat(64);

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
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'support', true)"), sql, params).then((rows) => rows[0]?.r);
const v7 = async () => (await ownerPool.query('SELECT uuidv7() AS id')).rows[0].id;

const text = async (user, body, id) =>
  as(user, 'SELECT app.send_support_message($1, $2, $3, NULL, NULL, NULL, NULL) AS r', [id ?? (await v7()), 'text', body]);
const reply = async (agent, conversationId, body, id) =>
  as(agent, 'SELECT app.reply_support_message($1, $2, $3, $4, NULL, NULL, NULL, NULL) AS r', [conversationId, id ?? (await v7()), 'text', body]);
const chat = (user, after = null, read = true) => as(user, 'SELECT app.support_chat($1, $2) AS r', [after, read]);
const queue = (agent) => as(agent, 'SELECT app.support_queue() AS r');
const open = (agent, id, after = null, read = true) => as(agent, 'SELECT app.support_conversation($1, $2, $3) AS r', [id, after, read]);
const take = (agent, id) => as(agent, 'SELECT app.take_support_conversation($1) AS r', [id]);
const conversationOf = async (user) =>
  (await ownerPool.query('SELECT * FROM support_conversation WHERE user_id = $1 AND deleted_at IS NULL', [user.id])).rows[0];

async function grant(group, user) {
  const role = (await ownerPool.query(
    `INSERT INTO role (economic_group_id, name) VALUES ($1, 'Fala com o suporte') RETURNING id`, [group.group.id])).rows[0];
  await ownerPool.query(`INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'support.chat'`, [role.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id) VALUES ($1, $2)', [user.id, role.id]);
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  ana = a.oneBranchUser;
  bia = b.twoBranchesUser;
  await grant(a, ana);
  await grant(b, bia);
  agent1 = a.secondAdmin;
  agent2 = b.secondAdmin;
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1), ($2)', [agent1.id, agent2.id]);
});

afterAll(closePools);

describe('chat de suporte', () => {
  it('sem a permissão ninguém conversa; o Gerente não ganha a permissão sozinho', async () => {
    await expect(text(a.twoBranchesUser, 'oi')).rejects.toSatisfy(hasCode('FA002'));
    await expect(chat(a.twoBranchesUser)).rejects.toSatisfy(hasCode('FA002'));
    await expect(as(a.twoBranchesUser, 'SELECT app.support_chat_unread() AS r')).rejects.toSatisfy(hasCode('FA002'));
    const manager = await ownerPool.query(
      `SELECT 1 FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
        WHERE rp.role_id = $1 AND p.code = 'support.chat' AND rp.deleted_at IS NULL`, [a.managerRole.id]);
    expect(manager.rows).toEqual([]);
    // Só a plataforma vê a fila e as conversas.
    await expect(queue(a.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(queue(ana)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('a primeira mensagem abre a conversa na fila; repetir o envio não duplica', async () => {
    expect(await chat(ana)).toEqual({ status: 'none', supportReadSeq: 0, attendantName: null, messages: [] });
    expect(await as(ana, 'SELECT app.support_chat_unread() AS r')).toBe(0);
    const id = await v7();
    const sent = await text(ana, '  Não consigo fechar o caixa 😟  ', id);
    expect(sent).toMatchObject({ id, fromSupport: false, authorName: ana.name, kind: 'text', body: 'Não consigo fechar o caixa 😟', file: null });
    expect(await text(ana, 'outro texto', id)).toEqual(sent);
    const mine = await chat(ana);
    expect(mine.status).toBe('waiting');
    expect(mine.messages).toEqual([sent]);
    // A mesma mensagem não serve para outra pessoa.
    await expect(text(bia, 'oi', id)).rejects.toSatisfy(hasCode('FA005'));

    const listed = (await queue(agent1)).filter((item) => item.userName === ana.name);
    expect(listed).toHaveLength(1);
    expect(listed[0]).toMatchObject({
      status: 'waiting', groupName: a.group.name, branches: [a.branch1.name], assignedName: null, mine: false,
      unread: 1, preview: 'Não consigo fechar o caixa 😟',
    });
    // O aviso de abertura fica antes da primeira mensagem.
    const events = await ownerPool.query('SELECT event, actor_name, after_seq FROM support_event WHERE conversation_id = $1', [listed[0].id]);
    expect(events.rows).toEqual([{ event: 'opened', actor_name: ana.name, after_seq: '0' }]);
  });

  it('mensagem vazia, longa demais ou de tipo desconhecido é recusada', async () => {
    await expect(text(ana, '   ')).rejects.toSatisfy(hasCode('FA593'));
    await expect(text(ana, 'x'.repeat(4001))).rejects.toSatisfy(hasCode('FA593'));
    await expect(as(ana, 'SELECT app.send_support_message($1, $2, $3, NULL, NULL, NULL, NULL) AS r', [await v7(), 'sticker', 'oi']))
      .rejects.toSatisfy(hasCode('FA005'));
    // O identificador vem do aparelho e precisa ser UUID v7.
    await expect(text(ana, 'oi', randomUUID())).rejects.toThrow();
  });

  it('fila: a mais antiga primeiro; quem pega atende, os outros não respondem', async () => {
    await text(bia, 'Bom dia');
    const waiting = (await queue(agent1)).filter((item) => item.status === 'waiting').map((item) => item.userName);
    expect(waiting.indexOf(ana.name)).toBeLessThan(waiting.indexOf(bia.name));
    const conversation = await conversationOf(ana);

    // Antes de pegar não dá para responder.
    await expect(reply(agent1, conversation.id, 'Olá')).rejects.toSatisfy(hasCode('FA598'));
    // Ver a conversa sem pegar não marca como lida.
    expect((await open(agent2, conversation.id)).messages).toHaveLength(1);
    expect((await chat(ana)).supportReadSeq).toBe(0);

    await take(agent1, conversation.id);
    await take(agent1, conversation.id); // repetir não muda nada
    await expect(take(agent2, conversation.id)).rejects.toSatisfy(hasCode('FA597'));
    await expect(reply(agent2, conversation.id, 'Olá')).rejects.toSatisfy(hasCode('FA597'));
    await expect(as(agent2, 'SELECT app.close_support_conversation($1) AS r', [conversation.id])).rejects.toSatisfy(hasCode('FA597'));
    await expect(reply(a.admin, conversation.id, 'Olá')).rejects.toSatisfy(hasCode('FA002'));

    const seen = await open(agent1, conversation.id);
    expect(seen).toMatchObject({ status: 'attending', mine: true, assignedName: agent1.name, userName: ana.name });
    expect(seen.events.map((event) => [event.event, event.actorName])).toEqual([['opened', ana.name], ['taken', agent1.name]]);
    const answer = await reply(agent1, conversation.id, 'Olá, Ana. Qual a mensagem que aparece?');
    expect(answer).toMatchObject({ fromSupport: true, authorName: agent1.name });

    // A pessoa vê o selo, depois a resposta; ao abrir, fica lido dos dois lados.
    expect(await as(ana, 'SELECT app.support_chat_unread() AS r')).toBe(1);
    expect((await open(agent1, conversation.id)).userReceivedSeq).toBe(answer.seq);
    expect((await open(agent1, conversation.id)).userReadSeq).toBeLessThan(answer.seq);
    const mine = await chat(ana);
    expect(mine).toMatchObject({ status: 'attending', attendantName: agent1.name });
    expect(mine.messages.map((message) => message.fromSupport)).toEqual([false, true]);
    expect(mine.supportReadSeq).toBe(answer.seq);
    expect(await as(ana, 'SELECT app.support_chat_unread() AS r')).toBe(0);
    expect((await open(agent1, conversation.id)).userReadSeq).toBe(answer.seq);
    // Só o que veio depois da posição pedida.
    expect((await chat(ana, mine.messages[0].seq)).messages).toEqual([answer]);
    expect((await open(agent1, conversation.id, answer.seq)).messages).toEqual([]);
  });

  it('devolver à fila, encerrar e reabrir com mensagem nova', async () => {
    const conversation = await conversationOf(ana);
    await as(agent1, 'SELECT app.release_support_conversation($1) AS r', [conversation.id]);
    expect(await conversationOf(ana)).toMatchObject({ status: 'waiting', assigned_to: null });
    expect((await chat(ana)).attendantName).toBeNull();

    await take(agent2, conversation.id);
    await as(agent2, 'SELECT app.close_support_conversation($1) AS r', [conversation.id]);
    await as(agent2, 'SELECT app.close_support_conversation($1) AS r', [conversation.id]);
    expect(await conversationOf(ana)).toMatchObject({ status: 'closed', assigned_to: agent2.id });
    await expect(reply(agent2, conversation.id, 'Mais alguma coisa?')).rejects.toSatisfy(hasCode('FA598'));
    expect((await chat(ana)).status).toBe('closed');

    const before = Date.now();
    await text(ana, 'Voltou a acontecer');
    const reopened = await conversationOf(ana);
    expect(reopened.status).toBe('waiting');
    expect(new Date(reopened.waiting_since).getTime()).toBeGreaterThanOrEqual(before - 5000);
    const events = await ownerPool.query('SELECT event FROM support_event WHERE conversation_id = $1 ORDER BY occurred_at, id', [conversation.id]);
    expect(events.rows.map((row) => row.event)).toEqual(['opened', 'taken', 'released', 'taken', 'closed', 'reopened']);
    // A reabertura aparece antes da mensagem que reabriu; os outros, depois da última mensagem da hora.
    const positions = await ownerPool.query('SELECT event, after_seq::int AS after FROM support_event WHERE conversation_id = $1 ORDER BY occurred_at, id', [conversation.id]);
    const last = (await chat(ana)).messages.at(-1).seq;
    expect(positions.rows.at(-1).after).toBeLessThan(last);
    expect(positions.rows.at(-2).after).toBe(positions.rows.at(-1).after);

    // Na fila, qualquer atendente encerra sem pegar.
    await as(agent1, 'SELECT app.close_support_conversation($1) AS r', [conversation.id]);
    expect((await conversationOf(ana)).status).toBe('closed');
    // E o atendente reabre uma encerrada pegando-a.
    await take(agent1, conversation.id);
    expect((await conversationOf(ana)).status).toBe('attending');
  });

  it('anexos: tipo e tamanho conferidos; só quem participa baixa', async () => {
    const check = (user, conversationId, kind, mime, size, duration = null) =>
      as(user, 'SELECT app.check_support_attachment($1, $2, $3, $4, $5) AS r', [conversationId, kind, mime, size, duration]);
    const conversation = await conversationOf(ana);
    await check(ana, null, 'image', 'image/jpeg', 10 * 1024 * 1024);
    await check(ana, null, 'video', 'video/mp4', 50 * 1024 * 1024);
    await check(ana, null, 'audio', 'audio/mp4', 300_000, 300);
    await expect(check(ana, null, 'image', 'image/jpeg', 10 * 1024 * 1024 + 1)).rejects.toSatisfy(hasCode('FA595'));
    await expect(check(ana, null, 'video', 'video/mp4', 50 * 1024 * 1024 + 1)).rejects.toSatisfy(hasCode('FA595'));
    await expect(check(ana, null, 'audio', 'audio/mp4', 300_000, 301)).rejects.toSatisfy(hasCode('FA595'));
    await expect(check(ana, null, 'image', 'application/pdf', 100)).rejects.toSatisfy(hasCode('FA594'));
    await expect(check(ana, null, 'image', 'video/mp4', 100)).rejects.toSatisfy(hasCode('FA594'));
    await expect(check(ana, null, 'text', null, 100)).rejects.toSatisfy(hasCode('FA005'));
    await expect(check(a.twoBranchesUser, null, 'image', 'image/jpeg', 100)).rejects.toSatisfy(hasCode('FA002'));
    // Pelo suporte: só o atendente da conversa.
    await check(agent1, conversation.id, 'image', 'image/png', 100);
    await expect(check(agent2, conversation.id, 'image', 'image/png', 100)).rejects.toSatisfy(hasCode('FA597'));
    await expect(check(ana, conversation.id, 'image', 'image/png', 100)).rejects.toSatisfy(hasCode('FA002'));

    const id = await v7();
    const sent = await as(ana, 'SELECT app.send_support_message($1, $2, $3, $4, $5, $6, $7) AS r',
      [id, 'audio', '', 'audio/mp4', 2048, SHA, 12]);
    expect(sent).toMatchObject({ kind: 'audio', body: '', file: { mime: 'audio/mp4', size: 2048, durationSeconds: 12, expired: false } });
    await expect(as(ana, 'SELECT app.send_support_message($1, $2, $3, $4, $5, $6, $7) AS r',
      [await v7(), 'image', '', 'image/jpeg', 2048, 'curto', null])).rejects.toSatisfy(hasCode('FA005'));
    expect((await queue(agent1)).find((item) => item.id === conversation.id).preview).toBe('audio');

    const file = (user) => as(user, 'SELECT app.support_message_file($1) AS r', [id]);
    expect(await file(ana)).toEqual({ conversationId: conversation.id, mime: 'audio/mp4', size: 2048 });
    expect(await file(agent2)).toEqual({ conversationId: conversation.id, mime: 'audio/mp4', size: 2048 });
    await expect(file(bia)).rejects.toSatisfy(hasCode('FA006'));
    await expect(file(a.admin)).rejects.toSatisfy(hasCode('FA006'));
  });

  it('depois de 10 dias a rotina tira o arquivo e a mensagem fica como expirada', async () => {
    const id = await v7();
    await as(ana, 'SELECT app.send_support_message($1, $2, $3, $4, $5, $6, $7) AS r', [id, 'image', 'Olha a tela', 'image/jpeg', 999, SHA, null]);
    const list = () => worker('SELECT app.support_files_to_expire() AS r');
    expect((await list()).map((item) => item.id)).not.toContain(id);
    await expect(as(agent1, 'SELECT app.support_files_to_expire() AS r')).rejects.toSatisfy(hasCode('FA002'));
    await expect(as(agent1, 'SELECT app.mark_support_files_removed($1) AS r', [[id]])).rejects.toSatisfy(hasCode('FA002'));
    // Ainda dentro do prazo, marcar não tem efeito.
    expect(await worker('SELECT app.mark_support_files_removed($1) AS r', [[id]])).toBe(0);

    await ownerPool.query('ALTER TABLE support_message DISABLE TRIGGER block_immutable_columns');
    await ownerPool.query("UPDATE support_message SET sent_at = now() - interval '10 days 1 minute' WHERE id = $1", [id]);
    await ownerPool.query('ALTER TABLE support_message ENABLE TRIGGER block_immutable_columns');
    const conversation = await conversationOf(ana);
    expect(await list()).toContainEqual({ id, conversationId: conversation.id });
    expect(await worker('SELECT app.mark_support_files_removed($1) AS r', [[id]])).toBe(1);
    expect((await list()).map((item) => item.id)).not.toContain(id);
    await expect(as(ana, 'SELECT app.support_message_file($1) AS r', [id])).rejects.toSatisfy(hasCode('FA596'));
    const message = (await chat(ana)).messages.find((item) => item.id === id);
    expect(message).toMatchObject({ body: 'Olha a tela', file: { expired: true } });
  });

  it('as mensagens não mudam e as tabelas não são lidas direto', async () => {
    const id = (await ownerPool.query('SELECT id FROM support_message LIMIT 1')).rows[0].id;
    await expect(ownerPool.query("UPDATE support_message SET body = 'outra' WHERE id = $1", [id])).rejects.toSatisfy(hasCode('FA104'));
    for (const table of ['support_conversation', 'support_message', 'support_event']) {
      await expect(run((c) => setUser(c, agent1.id), `SELECT * FROM ${table}`)).rejects.toThrow();
    }
  });
});
