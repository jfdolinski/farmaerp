import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';
// Últimas vendas do produto na janela do desconto do PDV: as 10 mais recentes da filial do caixa,
// com o desconto manual de cada uma, para repetir o mesmo percentual.
// calculada uma vez por dia pela rotina da API e descida com os dados do usuário.
let a;
let product;
const tag = () => randomBytes(3).toString('hex');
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

async function committed(setup, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), async (c) => (await c.query(sql, params)).rows);
let sequence = 0;
const push = (terminal, entries) => committed((c) => setTerminal(c, terminal.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}


async function cashier(terminal, branch) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [user.id, role.id]);
  const session = uuidV7();
  const [opened] = await push(terminal, [['cash_session_open', { id: session, operator_id: user.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened.status).toBe('applied');
  return { user, session, terminal };
}
let saleNumber = 600000 + randomInt(90000);
// Venda de um item do produto a R$ 20,00 com o desconto manual dado; devolve o código.
async function sell(who, discount, { soldAt = new Date(), quantity = 1 } = {}) {
  saleNumber += 1;
  const gross = 20 * quantity;
  const id = uuidV7();
  const [result] = await push(who.terminal, [['sale', {
    id, number: saleNumber, cash_session_id: who.session, operator_id: who.user.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: soldAt.toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity, unit_price: 20, discount, total: gross - discount }],
    payments: [{ id: uuidV7(), amount: gross - discount, method: 'cash' }],
    subtotal: gross, discount_total: discount, total: gross - discount,
  }]]);
  expect(result).toMatchObject({ status: 'applied' });
  return (await ownerPool.query('SELECT code FROM sale WHERE id = $1', [id])).rows[0].code;
}
const history = (terminal, userId) => committed((c) => setTerminal(c, terminal.id), async (c) =>
  (await c.query('SELECT app.pdv_product_sales($1, $2) AS r', [userId, product])).rows[0].r);

beforeAll(async () => {
  ({ a } = await createFixtures());
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto histórico ${tag()}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 20, NULL)', [product]);
});
afterAll(closePools);

describe('últimas vendas do produto no desconto', () => {
  it('as 10 mais recentes da filial do caixa, com o desconto manual e o percentual; canceladas e outra filial ficam fora', async () => {
    const ana = await cashier(a.terminal1, a.branch1);
    const base = Date.now() - 60 * 60 * 1000;
    const codes = [];
    for (let i = 0; i < 11; i += 1) codes.push(await sell(ana, i === 10 ? 3 : 1, { soldAt: new Date(base + i * 60_000) }));
    // Uma cancelada (a mais recente de todas) e uma de outra filial não aparecem.
    const canceled = await sell(ana, 2, { soldAt: new Date(base + 20 * 60_000), quantity: 2 });
    await ownerPool.query("UPDATE sale SET fiscal_status = 'canceled' WHERE code = $1 AND branch_id = $2", [canceled, a.branch1.id]);
    const bia = await cashier(a.terminal2, a.branch2);
    await sell(bia, 5, { soldAt: new Date(base + 30 * 60_000) });

    const rows = await history(a.terminal1, ana.user.id);
    expect(rows).toHaveLength(10);
    expect(rows.map((r) => r.sale_code)).toEqual(codes.slice(1).reverse());
    expect(rows[0]).toMatchObject({ seller_name: ana.user.name, quantity: 1, unit_price: 20, discount: 3, discount_percent: 15, total: 17 });
    expect(rows[1]).toMatchObject({ discount: 1, discount_percent: 5 });

    const other = await history(a.terminal2, bia.user.id);
    expect(other.map((r) => r.discount)).toEqual([5]);
  });

  it('só quem pode vender na filial do caixa consulta', async () => {
    const stranger = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Sem perfil ${tag()}`])).rows[0];
    await expect(history(a.terminal1, stranger.id)).rejects.toSatisfy(hasCode('FA002'));
    // A permissão de ver o custo existe e não vem dada a nenhum perfil.
    const given = (await ownerPool.query(
      "SELECT count(*)::int AS n FROM role_permission rp JOIN permission p ON p.id = rp.permission_id WHERE p.code = 'pdv.view_cost' AND rp.deleted_at IS NULL",
    )).rows[0].n;
    expect(given).toBe(0);
  });
});
