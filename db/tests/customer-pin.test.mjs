import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// PIN do cliente e os saldos da tela do cliente.

let a;
let b;
let cashier;
const newHash = () => `pbkdf2-sha256$210000$${randomBytes(16).toString('base64')}$${randomBytes(32).toString('base64')}`;

// CPF de teste, gerado ao acaso (nunca de pessoa real).
function cpf() {
  const digits = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(digits).size === 1) digits[0] = (digits[0] + 1) % 10;
  for (const size of [9, 10]) {
    const rest = (digits.slice(0, size).reduce((sum, d, i) => sum + d * (size + 1 - i), 0) * 10) % 11;
    digits.push(rest === 10 ? 0 : rest);
  }
  return digits.join('');
}
async function run(prepare, sql, params) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await prepare(client);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows[0]?.r;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const at = (terminal, sql, params) => run((client) => setTerminal(client, terminal.id), sql, params);
const as = (user, sql, params) => run((client) => setUser(client, user.id), sql, params);
const newCustomer = (group = a) => as(group.admin, 'SELECT app.create_customer($1::jsonb) AS r', [
  JSON.stringify({ personType: 'individual', document: cpf(), name: 'Cliente do PIN' }),
]);
const setPin = (customer, hash = newHash(), operator = a.admin, terminal = a.terminal1) =>
  at(terminal, 'SELECT app.pdv_set_customer_pin($1, $2, $3) AS r', [operator?.id ?? null, customer, hash]);
const status = (customer, terminal = a.terminal1) => at(terminal, 'SELECT app.pdv_customer_pin_status($1) AS r', [customer]);
const attempt = (customer, terminal = a.terminal1) => at(terminal, 'SELECT app.pdv_customer_pin_attempt($1) AS r', [customer]);
const balances = (customer, hash, terminal = a.terminal1) =>
  at(terminal, 'SELECT app.pdv_customer_balances($1, $2) AS r', [customer, hash]);
const events = async (customer) => (await ownerPool.query(
  'SELECT kind, operator_id, terminal_id FROM customer_pin_event WHERE customer_id = $1 ORDER BY created_at, id', [customer])).rows;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows: [user] } = await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${randomInt(1e6)}`],
  );
  const { rows: [role] } = await ownerPool.query("SELECT * FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  cashier = user;
});
afterAll(closePools);

describe('criar e trocar', () => {
  it('só com a permissão, e cada vez fica registrada', async () => {
    const customer = await newCustomer();
    expect(await status(customer)).toEqual({ hasPin: false, locked: false });
    await expect(setPin(customer, newHash(), cashier)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setPin(customer, newHash(), null)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setPin(customer, newHash(), b.admin)).rejects.toSatisfy(hasCode('FA002'));
    expect(await status(customer)).toEqual({ hasPin: false, locked: false });
    await setPin(customer);
    await setPin(customer, newHash(), a.admin, a.terminal2);
    expect(await status(customer)).toEqual({ hasPin: true, locked: false });
    expect(await events(customer)).toEqual([
      { kind: 'created', operator_id: a.admin.id, terminal_id: a.terminal1.id },
      { kind: 'reset', operator_id: a.admin.id, terminal_id: a.terminal2.id },
    ]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM customer_pin WHERE customer_id = $1', [customer])).rows[0].n).toBe(1);
  });

  it('cliente de outro grupo não existe para este caixa', async () => {
    const other = await newCustomer(b);
    for (const call of [() => status(other), () => setPin(other), () => attempt(other), () => balances(other, newHash())]) {
      await expect(call()).rejects.toSatisfy(hasCode('FA006'));
    }
  });

  it('o aplicativo não lê o hash nem chama as funções internas', async () => {
    const customer = await newCustomer();
    await setPin(customer);
    const rows = await run((client) => setUser(client, a.admin.id), 'SELECT count(*)::int AS r FROM v_customer_pin', []).catch(() => 0);
    expect(rows).toBe(0);
    await expect(as(a.admin, 'SELECT app.require_customer_pin_operator(NULL, NULL, NULL) AS r', [])).rejects.toMatchObject({ code: '42501' });
  });
});

describe('tentativas', () => {
  it('cinco, em toda a rede; depois bloqueia por 15 minutos', async () => {
    const customer = await newCustomer();
    expect(await attempt(customer)).toEqual({ status: 'none' });
    const hash = newHash();
    await setPin(customer, hash);
    const tries = [];
    for (let i = 0; i < 5; i += 1) tries.push(await attempt(customer, i % 2 ? a.terminal2 : a.terminal1));
    expect(tries.map((t) => t.lastTry)).toEqual([false, false, false, false, true]);
    expect(tries[0]).toMatchObject({ status: 'check', hash });
    await at(a.terminal1, 'SELECT app.pdv_customer_pin_locked($1) AS r', [customer]);
    expect(await attempt(customer, a.terminal2)).toEqual({ status: 'locked' });
    expect((await status(customer)).locked).toBe(true);
    expect((await events(customer)).map((e) => e.kind)).toEqual(['created', 'locked']);
    const { rows: [row] } = await ownerPool.query(
      'SELECT extract(epoch FROM locked_until - now())::int AS left FROM customer_pin WHERE customer_id = $1', [customer]);
    expect(row.left).toBeGreaterThan(14 * 60);
    expect(row.left).toBeLessThanOrEqual(15 * 60);
    // Vencido o bloqueio, a conta recomeça do zero.
    await ownerPool.query("UPDATE customer_pin SET locked_until = now() - interval '1 second' WHERE customer_id = $1", [customer]);
    expect(await attempt(customer)).toMatchObject({ status: 'check', lastTry: false });
  });

  it('muitas ao mesmo tempo não passam de cinco', async () => {
    const customer = await newCustomer();
    await setPin(customer);
    const results = await Promise.all(Array.from({ length: 8 }, () => attempt(customer)));
    expect(results.filter((r) => r.status === 'check')).toHaveLength(5);
  });

  it('o acerto zera a conta; o PIN novo desfaz o bloqueio', async () => {
    const customer = await newCustomer();
    const hash = newHash();
    await setPin(customer, hash);
    for (let i = 0; i < 4; i += 1) await attempt(customer);
    await balances(customer, hash);
    expect(await attempt(customer)).toMatchObject({ status: 'check', lastTry: false });
    for (let i = 0; i < 4; i += 1) await attempt(customer);
    expect((await status(customer)).locked).toBe(true);
    await setPin(customer);
    expect(await attempt(customer)).toMatchObject({ status: 'check', lastTry: false });
    // O PIN trocado no meio da conferência não abre os saldos.
    await expect(balances(customer, hash)).rejects.toSatisfy(hasCode('FA517'));
  });
});

describe('saldos', () => {
  it('sem consentimento nem crediário, nada; com eles, só o que o tablet mostra', async () => {
    const customer = await newCustomer();
    const hash = newHash();
    await setPin(customer, hash);
    expect(await balances(customer, hash)).toEqual({});
    await ownerPool.query(
      "INSERT INTO credit_account (economic_group_id, customer_id, home_branch_id, credit_limit) VALUES ($1, $2, $3, 250)",
      [a.group.id, customer, a.branch1.id]);
    expect(await balances(customer, hash)).toEqual({ credit: { limit: 250, available: 250, installments: [] } });
    await ownerPool.query("UPDATE credit_account SET status = 'blocked' WHERE customer_id = $1", [customer]);
    expect((await balances(customer, hash)).credit.available).toBe(0);
  });
});
