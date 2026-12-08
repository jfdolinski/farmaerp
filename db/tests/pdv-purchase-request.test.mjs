import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Anotação de compra e encomenda de cliente lançadas pelo PDV: sobem pela fila do terminal
// (purchase_request), e o caixa consulta as pendentes da loja e marca a entrega ao cliente.

let a;
let b;
let clerk;
let outsider;
let dipirona;
let customerId;
const tag = () => randomBytes(4).toString('hex');
let clockMs = Date.now();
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

async function tx(setup, work) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await work(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, work) => tx((c) => setUser(c, user.id), work);
const asTerminal = (terminal, work) => tx((c) => setTerminal(c, terminal.id), work);

let sequence = 0;
/** Sobe itens pela fila do terminal; devolve [situação, código] de cada um. */
async function push(payloads, terminal = a.terminal1, ids = []) {
  const results = await asTerminal(terminal, async (client) =>
    (await client.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(payloads.map((payload, index) => {
      sequence += 1;
      return { id: ids[index] ?? uuidV7(), sequence, kind: 'purchase_request', payload };
    }))])).rows[0].r.results);
  return results.map((r) => [r.status, r.code]);
}
const note = (overrides = {}) => ({ id: uuidV7(), kind: 'note', product_id: dipirona, quantity: null, customer_id: null, note: null, user_id: clerk.id, ...overrides });
const order = (overrides = {}) => note({ kind: 'customer_order', quantity: 2, customer_id: customerId, ...overrides });
const row = async (id) => (await ownerPool.query('SELECT * FROM purchase_request WHERE id = $1', [id])).rows[0];
const events = async (id) => (await ownerPool.query(
  'SELECT kind, user_id FROM purchase_request_event WHERE request_id = $1 ORDER BY created_at, id', [id])).rows;
const pending = (user = clerk, terminal = a.terminal1) => asTerminal(terminal, async (client) =>
  (await client.query('SELECT app.pdv_purchase_requests($1) AS r', [user.id])).rows[0].r);
const deliver = (id, user = clerk, terminal = a.terminal1) => asTerminal(terminal, async (client) =>
  (await client.query('SELECT app.pdv_purchase_request_deliver($1, $2) AS r', [user.id, id])).rows[0].r);

const newCustomer = (user, data) => asUser(user, async (client) =>
  (await client.query('SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({ personType: 'individual', document: cpf(), ...data })])).rows[0].id);

async function person(roleName, fixture = a) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [fixture.group.id, `${roleName} ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, fixture.branch1.id]);
  const role = (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [fixture.group.id, roleName])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, fixture.branch1.id]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  clerk = await person('Balconista');
  // Perfil sem purchases.request.
  outsider = a.oneBranchUser;
  dipirona = await asUser(a.admin, async (client) =>
    (await client.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Dipirona ${tag()}`, barcode: gtin() })])).rows[0].id);
  customerId = await newCustomer(a.admin, { name: `Maria Encomenda ${tag()}`, phone: '11988887777' });
});
afterAll(closePools);

describe('anotação e encomenda pelo PDV', () => {
  it('anotação e encomenda sobem pela fila com o id do caixa, a pessoa e o terminal', async () => {
    const noted = note({ note: '  cliente pediu a de 1 g  ' });
    const ordered = order({ quantity: 2.5 });
    expect(await push([noted, ordered])).toEqual([['applied', null], ['applied', null]]);

    expect(await row(noted.id)).toMatchObject({
      kind: 'note', status: 'open', branch_id: a.branch1.id, product_id: dipirona, quantity: null, customer_id: null,
      note: 'cliente pediu a de 1 g', requested_by: clerk.id, terminal_id: a.terminal1.id,
    });
    expect(await row(ordered.id)).toMatchObject({
      kind: 'customer_order', status: 'open', quantity: '2.500', customer_id: customerId, note: null, requested_by: clerk.id, terminal_id: a.terminal1.id,
    });
    expect(await events(ordered.id)).toEqual([{ kind: 'created', user_id: clerk.id }]);

    // Aparece para o comprador na retaguarda, como as lançadas lá.
    const seen = await asUser(a.admin, async (client) => (await client.query('SELECT app.purchase_requests($1) AS r', [a.branch1.id])).rows[0].r);
    expect(seen.requests.find((r) => r.id === ordered.id)).toMatchObject({ kind: 'customer_order', quantity: 2.5, requestedBy: clerk.name });
  });

  it('o mesmo lançamento de novo não duplica; o id de outro terminal é recusado', async () => {
    const noted = note();
    expect(await push([noted])).toEqual([['applied', null]]);
    // Reenvio com outro item de fila (o caixa perdeu a resposta): nada muda.
    expect(await push([{ ...noted, note: 'outro recado' }])).toEqual([['applied', null]]);
    expect((await row(noted.id)).note).toBeNull();
    expect(await events(noted.id)).toHaveLength(1);

    const [[status, code]] = await push([{ ...noted, user_id: a.admin.id }], a.terminal2);
    expect([status, code]).toEqual(['conflict', 'FA963']);
  });

  it('formato errado, pessoa sem permissão, produto e cliente inválidos são recusados', async () => {
    const bad = [
      note({ id: 'não é uuid' }),
      note({ kind: 'other' }),
      note({ quantity: 1 }),
      note({ customer_id: customerId }),
      note({ note: 'x'.repeat(301) }),
      note({ note: 12 }),
      order({ quantity: null }),
      order({ quantity: '2' }),
      order({ quantity: 1.2345 }),
      order({ customer_id: null }),
    ];
    for (const payload of bad) {
      expect(await push([payload]), JSON.stringify(payload)).toEqual([['conflict', 'FA962']]);
    }
    expect(await push([order({ quantity: 0 })])).toEqual([['conflict', 'FA258']]);
    // Sem purchases.request na filial, de outro grupo ou desconhecida.
    for (const user of [outsider, b.admin, { id: uuidV7() }]) {
      expect(await push([note({ user_id: user.id })])).toEqual([['conflict', 'FA002']]);
    }
    // A pessoa só atende a filial 1: no terminal da filial 2 não lança.
    expect(await push([note()], a.terminal2)).toEqual([['conflict', 'FA002']]);
    expect(await push([note({ product_id: uuidV7() })])).toEqual([['conflict', 'FA970']]);
    const foreign = await newCustomer(b.admin, { name: `Outro grupo ${tag()}` });
    expect(await push([order({ customer_id: foreign })])).toEqual([['conflict', 'FA258']]);
    expect(await push([order({ customer_id: uuidV7() })])).toEqual([['conflict', 'FA258']]);
  });

  it('o caixa vê as pendentes da loja e marca a encomenda como entregue', async () => {
    const noted = note({ note: 'acabou na prateleira' });
    const ordered = order({ quantity: 3 });
    await push([noted, ordered]);

    const list = await pending();
    expect(list.total).toBeGreaterThanOrEqual(2);
    expect(list.waiting).toBeGreaterThanOrEqual(2);
    const shownOrder = list.requests.find((r) => r.id === ordered.id);
    expect(shownOrder).toMatchObject({
      kind: 'customer_order', status: 'open', productId: dipirona, quantity: 3, requestedBy: clerk.name, canDeliver: true, stock: 0, orderNumber: null,
    });
    expect(shownOrder.customerName).toMatch(/^Maria Encomenda/);
    // Telefone e documento do cliente não vão para o caixa.
    expect(JSON.stringify(list)).not.toContain('11988887777');
    expect(list.requests.find((r) => r.id === noted.id)).toMatchObject({ kind: 'note', note: 'acabou na prateleira', canDeliver: false, customerName: null });
    // Das mais novas para as mais antigas.
    expect(list.requests.findIndex((r) => r.id === ordered.id)).toBeLessThan(list.requests.findIndex((r) => r.id === noted.id));

    expect(await deliver(ordered.id)).toEqual({ id: ordered.id, status: 'delivered' });
    expect(await row(ordered.id)).toMatchObject({ status: 'delivered' });
    expect((await row(ordered.id)).finished_at).not.toBeNull();
    expect(await events(ordered.id)).toEqual([{ kind: 'created', user_id: clerk.id }, { kind: 'delivered', user_id: clerk.id }]);
    // Entregue sai das pendentes; de novo não vale; anotação não se entrega.
    expect((await pending()).requests.some((r) => r.id === ordered.id)).toBe(false);
    await expect(deliver(ordered.id)).rejects.toSatisfy(hasCode('FA259'));
    await expect(deliver(noted.id)).rejects.toSatisfy(hasCode('FA259'));
  });

  it('consulta e entrega: só terminal ativo, pessoa com permissão e pedido da própria filial', async () => {
    const ordered = order();
    await push([ordered]);
    await expect(pending(outsider)).rejects.toSatisfy(hasCode('FA002'));
    await expect(pending(b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(deliver(ordered.id, outsider)).rejects.toSatisfy(hasCode('FA002'));
    // Terminal de outra filial: o administrador vê a lista de lá, sem o pedido da filial 1, e não o entrega.
    expect((await pending(a.admin, a.terminal2)).requests.some((r) => r.id === ordered.id)).toBe(false);
    await expect(deliver(ordered.id, a.admin, a.terminal2)).rejects.toSatisfy(hasCode('FA006'));
    await expect(deliver(uuidV7())).rejects.toSatisfy(hasCode('FA006'));
    // Sem terminal (sessão de usuário da retaguarda) não consulta por aqui.
    await expect(asUser(a.admin, (client) => client.query('SELECT app.pdv_purchase_requests($1)', [a.admin.id]))).rejects.toSatisfy(hasCode('FA306'));

    await ownerPool.query(`UPDATE terminal SET status = 'blocked' WHERE id = $1`, [a.terminal1.id]);
    try {
      await expect(pending()).rejects.toSatisfy(hasCode('FA304'));
      await expect(deliver(ordered.id)).rejects.toSatisfy(hasCode('FA304'));
    } finally {
      await ownerPool.query(`UPDATE terminal SET status = 'active' WHERE id = $1`, [a.terminal1.id]);
    }
    expect(await deliver(ordered.id)).toEqual({ id: ordered.id, status: 'delivered' });
  });
});
