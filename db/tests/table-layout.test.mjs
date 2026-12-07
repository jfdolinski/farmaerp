import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setTerminal } from './helpers.mjs';

// Colunas das consultas do PDV escolhidas por usuário: sobem pela outbox (table_layout), ficam na
// central e descem com os dados do usuário. Vale a escolha mais nova.
let a;
let b;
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
const iso = (offsetMs = 0) => new Date(Date.now() + offsetMs).toISOString();

let sequence = 0;
async function push(entries, terminal = a.terminal1) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    const { rows } = await client.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify(entries.map(([kind, payload]) => {
      sequence += 1;
      return { id: uuidV7(), sequence, kind, payload };
    }))]);
    await client.query('COMMIT');
    return rows[0].r.results;
  } finally {
    client.release();
  }
}
const codes = (results) => results.map((r) => [r.status, r.code]);
const person = async (groupFixture = a) => {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [groupFixture.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, groupFixture.branch1.id]);
  const role = (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [groupFixture.group.id, 'Operador de caixa'])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, groupFixture.branch1.id]);
  return user;
};
const layout = (userId, overrides = {}) => ({
  user_id: userId, table_key: 'sales.list', shown: ['data_e_hora', 'total', 'codigo'], hidden: ['caixa'], changed_at: iso(), ...overrides,
});
const layoutsOf = async (userId) => (await ownerPool.query(
  "SELECT d.data -> 'table_layouts' AS layouts FROM app.pdv_user_data($1, ARRAY[$2]::uuid[]) d", [a.branch1.id, userId],
)).rows[0].layouts;
const rowsOf = async (userId) => (await ownerPool.query('SELECT * FROM user_table_layout WHERE user_id = $1 ORDER BY table_key', [userId])).rows;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('colunas das consultas do PDV por usuário', () => {
  it('escolha vinda do PDV fica na central, na ordem, e desce com os dados do usuário', async () => {
    const someone = await person();
    expect(await layoutsOf(someone.id)).toEqual({});
    const mark = async () => (await ownerPool.query(
      "SELECT xid::text FROM sync_change WHERE entity = 'user' AND entity_id = $1 AND deleted_at IS NULL", [someone.id],
    )).rows.map((r) => r.xid);
    const before = await mark();
    const chosen = layout(someone.id, { changed_at: '2026-12-07T10:00:00.123Z' });
    expect(codes(await push([['table_layout', chosen]]))).toEqual([['applied', null]]);
    const [row] = await rowsOf(someone.id);
    expect(row).toMatchObject({ table_key: 'sales.list', shown: ['data_e_hora', 'total', 'codigo'], hidden: ['caixa'], terminal_id: a.terminal1.id });
    expect(await layoutsOf(someone.id)).toEqual({
      'sales.list': { shown: ['data_e_hora', 'total', 'codigo'], hidden: ['caixa'], changed_at: '2026-12-07T10:00:00.123Z' },
    });
    // A pessoa é marcada de novo (transação da escolha) para descer aos PDVs.
    const after = await mark();
    expect(after).toHaveLength(1);
    expect(after).not.toEqual(before);
  });

  it('a mais nova vale: a atrasada (de outro caixa) é ignorada sem conflito; a nova substitui; voltar ao padrão', async () => {
    const someone = await person();
    expect(codes(await push([['table_layout', layout(someone.id, { changed_at: iso(), shown: ['total'], hidden: [] })]]))).toEqual([['applied', null]]);
    // Feita antes (outro caixa sem internet): não volta atrás e não vira conflito.
    expect(codes(await push([['table_layout', layout(someone.id, { changed_at: iso(-60_000), shown: ['codigo'] })]], a.terminal2)))
      .toEqual([['applied', null]]);
    expect((await rowsOf(someone.id)).map((r) => r.shown)).toEqual([['total']]);
    // Mais nova: substitui, na mesma linha.
    expect(codes(await push([['table_layout', layout(someone.id, { changed_at: iso(60_000), shown: ['cliente', 'total'], hidden: ['codigo'] })]]))).toEqual([['applied', null]]);
    let rows = await rowsOf(someone.id);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ shown: ['cliente', 'total'], hidden: ['codigo'] });
    // Voltar ao padrão: as duas listas vazias.
    expect(codes(await push([['table_layout', layout(someone.id, { changed_at: iso(120_000), shown: [], hidden: [] })]]))).toEqual([['applied', null]]);
    rows = await rowsOf(someone.id);
    expect(rows[0]).toMatchObject({ shown: [], hidden: [] });
    // Outra tabela é outra escolha.
    expect(codes(await push([['table_layout', layout(someone.id, { table_key: 'customer.recent' })]]))).toEqual([['applied', null]]);
    expect(Object.keys(await layoutsOf(someone.id)).sort()).toEqual(['customer.recent', 'sales.list']);
  });

  it('fora do formato, coluna repetida ou pessoa de outro grupo: conflito, sem gravar', async () => {
    const someone = await person();
    const stranger = await person(b);
    const bad = [
      layout(someone.id, { table_key: 'Vendas' }),
      layout(someone.id, { shown: ['Data e hora'] }),
      layout(someone.id, { shown: 'total' }),
      layout(someone.id, { shown: [1] }),
      layout(someone.id, { hidden: Array.from({ length: 41 }, (_, i) => `c${i}`) }),
      layout(someone.id, { changed_at: '2026-13-40T10:00:00Z' }),
      layout(someone.id, { changed_at: 'ontem' }),
      layout(someone.id, { user_id: 'x' }),
    ];
    for (const payload of bad) {
      expect(codes(await push([['table_layout', payload]])), JSON.stringify(payload)).toEqual([['conflict', 'FA962']]);
    }
    expect(codes(await push([['table_layout', layout(someone.id, { shown: ['total', 'total'], hidden: [] })]]))).toEqual([['conflict', 'FA962']]);
    expect(codes(await push([['table_layout', layout(someone.id, { shown: ['total'], hidden: ['total'] })]]))).toEqual([['conflict', 'FA962']]);
    expect(codes(await push([['table_layout', layout(stranger.id)]]))).toEqual([['conflict', 'FA004']]);
    expect(await rowsOf(someone.id)).toEqual([]);
    expect(await rowsOf(stranger.id)).toEqual([]);
  });

  it('o mesmo item reenviado (sem resposta da primeira vez) não grava duas vezes', async () => {
    const someone = await person();
    const item = { id: uuidV7(), sequence: (sequence += 1), kind: 'table_layout', payload: layout(someone.id) };
    const send = async () => {
      const client = await appPool.connect();
      try {
        await client.query('BEGIN');
        await setTerminal(client, a.terminal1.id);
        const { rows } = await client.query('SELECT app.pdv_push($1::jsonb) AS r', [JSON.stringify([item])]);
        await client.query('COMMIT');
        return rows[0].r.results[0].status;
      } finally {
        client.release();
      }
    };
    expect(await send()).toBe('applied');
    expect(await send()).toBe('duplicate');
    expect(await rowsOf(someone.id)).toHaveLength(1);
  });

  it('a tabela não abre para a aplicação nem deixa trocar a pessoa ou a tabela da escolha', async () => {
    const someone = await person();
    await push([['table_layout', layout(someone.id)]]);
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await setTerminal(client, a.terminal1.id);
      await expect(client.query('SELECT * FROM user_table_layout WHERE user_id = $1', [someone.id])).rejects.toThrow(/permission denied/);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
    const other = await person();
    await expect(ownerPool.query('UPDATE user_table_layout SET user_id = $2 WHERE user_id = $1', [someone.id, other.id])).rejects.toThrow();
    await expect(ownerPool.query("UPDATE user_table_layout SET table_key = 'sales.items' WHERE user_id = $1", [someone.id])).rejects.toThrow();
  });
});
