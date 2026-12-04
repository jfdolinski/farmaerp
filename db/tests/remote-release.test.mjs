import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Liberação à distância: o caixa pede, quem tem a permissão da operação na filial responde, e o
// caixa usa a liberação uma vez, dentro do prazo.

let a;
let b;
let operator;
let manager;
let managerTwo;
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
const asTerminal = (sql, params, terminal = a.terminal1) => run((client) => setTerminal(client, terminal.id), sql, params);
const asPerson = (user, sql, params) => run((client) => setUser(client, user.id), sql, params);

const request = async (data = {}, terminal = a.terminal1) =>
  (await asTerminal('SELECT app.pdv_release_request($1::jsonb) AS r', [JSON.stringify({
    operatorId: operator.id, permission: 'sales.zero_stock_release', description: 'Venda sem estoque de produto de teste', ...data,
  })], terminal))[0].r;
const status = async (id, terminal = a.terminal1) => (await asTerminal('SELECT app.pdv_release_request_status($1) AS r', [id], terminal))[0].r;
const consume = async (id) => (await asTerminal('SELECT app.pdv_release_request_consume($1) AS r', [id]))[0].r;
const answer = async (user, id, approve, reason = null) =>
  (await asPerson(user, 'SELECT app.answer_release_request($1, $2, $3) AS r', [id, approve, reason]))[0].r;
const list = async (user) => (await asPerson(user, 'SELECT app.release_requests() AS r'))[0].r;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), a.branch1.id]);
    return user;
  };
  operator = await person(`Operador liberação ${tag()}`, 'Operador de caixa');
  manager = await person(`Gerente liberação ${tag()}`, 'Gerente');
  managerTwo = await person(`Gerente dois liberação ${tag()}`, 'Gerente');
});

afterAll(closePools);

describe('liberação à distância', () => {
  it('o caixa pede, o gerente aprova e o caixa usa uma vez só', async () => {
    const asked = await request();
    expect(asked.status).toBe('pending');
    expect((await status(asked.id)).status).toBe('pending');

    const pending = (await list(manager)).pending;
    const mine = pending.find((p) => p.id === asked.id);
    expect(mine).toMatchObject({ requesterName: operator.name, permission: 'sales.zero_stock_release', coversLimit: true, status: 'pending' });
    // O operador não tem a permissão: não vê pedido para responder.
    expect((await list(operator)).pending).toEqual([]);

    expect(await answer(manager, asked.id, true)).toMatchObject({ status: 'approved' });
    const approved = await status(asked.id);
    expect(approved).toMatchObject({ status: 'approved', releasedBy: { id: manager.id, name: manager.name } });

    expect((await consume(asked.id)).status).toBe('used');
    await expect(consume(asked.id)).rejects.toSatisfy(hasCode('FA537'));
    // A primeira resposta vale: outra pessoa não responde de novo.
    await expect(answer(managerTwo, asked.id, false, 'Tarde demais')).rejects.toSatisfy(hasCode('FA536'));

    const recent = (await list(manager)).recent.find((r) => r.id === asked.id);
    expect(recent).toMatchObject({ status: 'used', answeredByName: manager.name });
  });

  it('recusar pede o motivo, e o caixa vê a recusa', async () => {
    const asked = await request();
    await expect(answer(manager, asked.id, false, '  ')).rejects.toSatisfy(hasCode('FA302'));
    await answer(manager, asked.id, false, 'Desconto alto demais');
    expect(await status(asked.id)).toMatchObject({ status: 'denied', reason: 'Desconto alto demais', releasedBy: null });
    await expect(consume(asked.id)).rejects.toSatisfy(hasCode('FA537'));
  });

  it('quem pede não libera para si, e sem a permissão na filial ninguém libera', async () => {
    const own = await request({ operatorId: manager.id });
    await expect(answer(manager, own.id, true)).rejects.toSatisfy(hasCode('FA950'));
    expect((await list(manager)).pending.find((p) => p.id === own.id)).toBeUndefined();
    await expect(answer(operator, own.id, true)).rejects.toSatisfy(hasCode('FA538'));
    // Outro grupo nem enxerga o pedido.
    await expect(answer(b.admin, own.id, true)).rejects.toSatisfy(hasCode('FA006'));
    expect(await answer(managerTwo, own.id, true)).toMatchObject({ status: 'approved' });
  });

  it('o limite de quem responde precisa cobrir o valor', async () => {
    // Gerente: desconto até 10%.
    const high = await request({ limitType: 'sale_discount', value: 30 });
    expect((await list(manager)).pending.find((p) => p.id === high.id)).toMatchObject({ coversLimit: false, value: 30, unit: 'percent' });
    await expect(answer(manager, high.id, true)).rejects.toSatisfy(hasCode('FA539'));
    // O administrador não tem teto.
    expect(await answer(a.admin, high.id, true)).toMatchObject({ status: 'approved' });

    const low = await request({ limitType: 'sale_discount', value: 8 });
    expect(await answer(manager, low.id, true)).toMatchObject({ status: 'approved' });
  });

  it('o pedido vence em 5 minutos, e a liberação aprovada também', async () => {
    const asked = await request();
    await ownerPool.query("UPDATE release_request SET expires_at = now() - interval '1 second' WHERE id = $1", [asked.id]);
    expect((await status(asked.id)).status).toBe('expired');
    expect((await list(manager)).pending.find((p) => p.id === asked.id)).toBeUndefined();
    await expect(answer(manager, asked.id, true)).rejects.toSatisfy(hasCode('FA535'));

    const late = await request();
    await answer(manager, late.id, true);
    await ownerPool.query("UPDATE release_request SET answered_at = now() - interval '6 minutes' WHERE id = $1", [late.id]);
    expect((await status(late.id)).status).toBe('expired');
    await expect(consume(late.id)).rejects.toSatisfy(hasCode('FA535'));
  });

  it('um pedido novo cancela o pendente do mesmo terminal; repetir o envio não duplica', async () => {
    const first = await request();
    const id = (await ownerPool.query('SELECT uuidv7() AS id')).rows[0].id;
    const second = await request({ id });
    expect(second.id).toBe(id);
    expect((await status(first.id)).status).toBe('canceled');
    await expect(answer(manager, first.id, true)).rejects.toSatisfy(hasCode('FA536'));

    const again = await request({ id });
    expect(again).toMatchObject({ id, status: 'pending' });
    const count = await ownerPool.query('SELECT count(*)::int AS n FROM release_request WHERE id = $1', [id]);
    expect(count.rows[0].n).toBe(1);

    // O caixa desiste.
    await asTerminal('SELECT app.pdv_release_request_cancel($1)', [id]);
    expect((await status(id)).status).toBe('canceled');
    // Outro terminal não consulta o pedido deste.
    await expect(status(id, a.terminal2 ?? b.terminal1)).rejects.toSatisfy(hasCode('FA006'));
  });

  it('pedido incompleto ou com operador de fora é recusado', async () => {
    await expect(request({ description: ' ' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(request({ permission: 'nao.existe' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(request({ limitType: 'sale_discount' })).rejects.toSatisfy(hasCode('FA005'));
    await expect(request({ value: 10 })).rejects.toSatisfy(hasCode('FA005'));
    await expect(request({ limitType: 'sale_discount', value: -1 })).rejects.toSatisfy(hasCode('FA005'));
    await expect(request({ operatorId: b.admin.id })).rejects.toSatisfy(hasCode('FA005'));
    await expect(request({ operatorId: 'x' })).rejects.toSatisfy(hasCode('FA005'));
  });
});
