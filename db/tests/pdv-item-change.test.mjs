import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setTerminal } from './helpers.mjs';

// Excluir item e diminuir a quantidade na venda em andamento (0350): registro vindo do PDV, com alerta
// quando quem respondeu não tinha a permissão da tela.

let a;
let b;
const people = {};
let clockMs = Date.now();
let sequence = 0;

function uuidV7() {
  clockMs += 1;
  const bytes = randomBytes(16);
  bytes.writeUIntBE(clockMs, 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

async function asTerminal(terminal, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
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

async function push(terminal, kind, payload) {
  sequence += 1;
  const rows = await asTerminal(terminal, 'SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([
    { id: uuidV7(), sequence: Date.now() * 10 + sequence, kind, payload },
  ])]);
  return rows[0].r.results[0];
}

/** Pessoa do grupo A com o perfil padrão dado, na filial 1. */
async function personWith(roleName) {
  const { rows: [user] } = await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${roleName} ${randomInt(1e6)}`],
  );
  const { rows: [role] } = await ownerPool.query('SELECT * FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, roleName]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  return user;
}

/** EAN-13 interno, com o dígito verificador certo. */
function barcode() {
  const body = `200${String(randomInt(1e9)).padStart(9, '0')}`;
  const total = [...body].reduce((sum, digit, index) => sum + Number(digit) * (index % 2 === 0 ? 1 : 3), 0);
  return `${body}${(10 - (total % 10)) % 10}`;
}

let productA;
let productB;
const CODES = ['pdv.sale_item_reduce', 'pdv.sale_item_remove', 'pdv.self_service_item_reduce', 'pdv.self_service_item_remove', 'pdv.self_service_item_weigh'];

const change = (overrides = {}) => ({
  id: uuidV7(), screen: 'cashier', action: 'reduce', product_id: productA, previous_quantity: 3, quantity: 1.5, amount: 19.35,
  user_id: people.cashier.id, authorized_by: people.manager.id, changed_at: '2026-12-26T18:00:00.000Z', ...overrides,
});
const stored = async (id) => (await ownerPool.query('SELECT * FROM pdv_item_change WHERE id = $1', [id])).rows[0];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  for (const [key, role] of [['manager', 'GERENTE'], ['cashier', 'OPERADOR DE CAIXA']]) people[key] = await personWith(role);
  // Produto e código na mesma transação (o código principal é conferido no fim dela).
  const product = async (group) => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const { rows: [row] } = await client.query(
        'INSERT INTO product (economic_group_id, display_name) VALUES ($1, $2) RETURNING id', [group, `Produto ${randomInt(1e6)}`],
      );
      await client.query(
        'INSERT INTO product_barcode (economic_group_id, product_id, code, is_primary, is_internal) VALUES ($1, $2, $3, true, true)',
        [group, row.id, barcode()],
      );
      await client.query('COMMIT');
      return row.id;
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
  };
  productA = await product(a.group.id);
  productB = await product(b.group.id);
});
afterAll(closePools);

describe('permissões', () => {
  it('nenhum perfil padrão recebe; só o Administrador tem', async () => {
    const { rows } = await ownerPool.query(`
      SELECT DISTINCT r.system_key FROM role r
        JOIN role_permission rp ON rp.role_id = r.id AND rp.deleted_at IS NULL
        JOIN permission p ON p.id = rp.permission_id
       WHERE r.economic_group_id = $1 AND p.code = ANY ($2)`, [a.group.id, CODES]);
    expect(rows.filter((row) => row.system_key !== 'administrator')).toEqual([]);
    for (const code of CODES) {
      const has = async (user) => (await ownerPool.query('SELECT app.user_has_permission($1, $2, $3) AS ok', [user.id, code, a.branch1.id])).rows[0].ok;
      expect([await has(a.admin), await has(people.manager), await has(people.cashier)]).toEqual([true, false, false]);
    }
  });
});

describe('item excluído ou diminuído no PDV', () => {
  it('registra o antes e o depois, quem estava e quem liberou; o alerta segue a permissão da ação e da tela', async () => {
    // Ninguém tem ainda: o registro entra com o alerta.
    const early = change();
    expect(await push(a.terminal1, 'item_change', early)).toMatchObject({ status: 'applied' });
    expect(await stored(early.id)).toMatchObject({
      economic_group_id: a.group.id, branch_id: a.branch1.id, terminal_id: a.terminal1.id, screen: 'cashier', action: 'reduce',
      product_id: productA, previous_quantity: '3.000', quantity: '1.500', amount: '19.35',
      user_id: people.cashier.id, authorized_by: people.manager.id, alert: 'release_permission',
    });
    // O gerente recebe só "diminuir no caixa".
    await ownerPool.query(`
      INSERT INTO role_permission (role_id, permission_id)
      SELECT r.id, p.id FROM role r, permission p
       WHERE r.economic_group_id = $1 AND r.name = 'GERENTE' AND p.code = 'pdv.sale_item_reduce'`, [a.group.id]);
    const cases = [
      [change(), null],
      [change({ user_id: people.manager.id, authorized_by: null }), null],
      [change({ action: 'remove', quantity: 0 }), 'release_permission'],
      [change({ screen: 'self_service' }), 'release_permission'],
      [change({ screen: 'self_service', action: 'remove', quantity: 0, authorized_by: a.admin.id }), null],
      [change({ screen: 'self_service', action: 'weigh', previous_quantity: 0, quantity: 0.35 }), 'release_permission'],
      [change({ screen: 'self_service', action: 'weigh', previous_quantity: 0.35, quantity: 0.4, authorized_by: a.admin.id }), null],
    ];
    for (const [payload, alert] of cases) {
      expect(await push(a.terminal1, 'item_change', payload)).toMatchObject({ status: 'applied' });
      expect((await stored(payload.id)).alert).toBe(alert);
    }
  });

  it('recusa formato errado, quantidade que não diminui, pessoa ou produto de outro grupo e repetido', async () => {
    for (const bad of [
      change({ screen: 'quote' }),
      change({ screen: null }),
      change({ action: 'increase' }),
      change({ quantity: 3 }),
      change({ quantity: 0 }),
      change({ action: 'remove', quantity: 1 }),
      // Peso confirmado: só no autoatendimento, e só para lançar ou aumentar.
      change({ action: 'weigh', previous_quantity: 0, quantity: 0.35 }),
      change({ action: 'weigh', screen: 'self_service', previous_quantity: 1, quantity: 0.35 }),
      change({ previous_quantity: '3' }),
      change({ amount: -1 }),
      change({ user_id: null }),
      change({ product_id: 'x' }),
      change({ authorized_by: people.cashier.id }),
      change({ changed_at: '2026-12-26 18:00' }),
      change({ id: '019a0000-0000-4000-8000-000000000001' }),
    ]) {
      expect(await push(a.terminal1, 'item_change', bad)).toMatchObject({ status: 'conflict', code: 'FA962' });
    }
    for (const other of [change({ user_id: b.admin.id }), change({ authorized_by: b.admin.id }), change({ product_id: productB })]) {
      expect(await push(a.terminal1, 'item_change', other)).toMatchObject({ status: 'conflict', code: 'FA004' });
    }
    const once = change();
    expect(await push(a.terminal1, 'item_change', once)).toMatchObject({ status: 'applied' });
    expect(await push(a.terminal1, 'item_change', once)).toMatchObject({ status: 'conflict', code: 'FA963' });
  });

  it('ninguém altera o registro; a retaguarda vê só o próprio grupo', async () => {
    const one = change();
    await push(a.terminal1, 'item_change', one);
    await expect(ownerPool.query('UPDATE pdv_item_change SET amount = 1 WHERE id = $1', [one.id])).rejects.toThrow();
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      for (const [user, count] of [[b.admin.id, 0], [a.admin.id, 1]]) {
        await client.query("SELECT set_config('app.user_id', $1, true)", [user]);
        expect((await client.query('SELECT count(*)::int AS n FROM v_pdv_item_change WHERE id = $1', [one.id])).rows[0].n).toBe(count);
      }
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
