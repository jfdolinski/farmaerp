import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Cadastro de operações (natureza da operação): carga inicial, parâmetros, CFOP por sentido,
// CFOP em uma só operação do grupo, permissões e isolamento entre grupos.

let a;
let b;
let viewer;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const list = (client) => client.query('SELECT app.fiscal_operations() AS x').then((r) => r.rows[0].x);
const save = (client, id, data) =>
  client.query('SELECT app.save_fiscal_operation($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const find = (x, id) => x.operations.find((o) => o.id === id);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Consulta ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Consulta ${tag()}`])).rows[0];
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'fiscal.view'", [role.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  viewer = user;
});
afterAll(closePools);

describe('cadastro de operações', () => {
  it('o grupo nasce com as operações que o Suri já pratica e os CFOP de cada uma', async () => {
    await asUser(a.admin.id, async (client) => {
      const x = await list(client);
      expect(x.can_manage).toBe(true);
      expect(x.operations.map((o) => `${o.direction}:${o.name}`)).toEqual([
        'entry:BONIFICACAO', 'entry:COMPRA DE MERCADORIA', 'entry:DEVOLUCAO DE VENDA', 'entry:TRANSFERENCIA DE MERCADORIA',
        'exit:DEVOLUCAO DE COMPRA', 'exit:TRANSFERENCIA DE MERCADORIA', 'exit:VENDA']);
      expect(x.operations.find((o) => o.kind === 'purchase')).toMatchObject({
        moves_stock: true, generates_finance: true, updates_cost: true, purpose: 1, requires_reference: false, is_active: true,
        cfops: ['1102', '1403', '2102', '2403'] });
      expect(x.operations.find((o) => o.kind === 'purchase_return')).toMatchObject({
        purpose: 4, requires_reference: true, updates_cost: false, cfops: ['5202', '5411', '6202', '6411'] });
      // A bonificação nasce inativa: só vale depois que o grupo ativar.
      expect(x.operations.find((o) => o.kind === 'bonus')).toMatchObject({
        is_active: false, moves_stock: true, generates_finance: false, updates_cost: false, cfops: ['1910', '2910'] });
    });
  });

  it('cria, altera os parâmetros e troca a lista de CFOP sem apagar linha', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await save(client, null, { name: '  Amostra   recebida ', direction: 'entry', kind: 'bonus', cfops: ['1917', '2917', '1917'] });
      expect(find(await list(client), id)).toMatchObject({
        name: 'AMOSTRA RECEBIDA', direction: 'entry', kind: 'bonus', moves_stock: true, generates_finance: false,
        updates_cost: false, purpose: 1, requires_reference: false, is_active: true, cfops: ['1917', '2917'] });
      // Sem cfops no pedido, a lista fica como está; com cfops, o que não vier sai.
      await save(client, id, { name: 'Amostra', kind: 'bonus', updatesCost: true, movesStock: false, isActive: false });
      expect(find(await list(client), id)).toMatchObject({
        name: 'AMOSTRA', updates_cost: true, moves_stock: false, is_active: false, cfops: ['1917', '2917'] });
      await save(client, id, { name: 'Amostra', kind: 'bonus', cfops: ['2917', '1918'] });
      expect(find(await list(client), id).cfops).toEqual(['1918', '2917']);
      const lines = (await client.query('SELECT cfop, deleted_at IS NULL AS live FROM fiscal_operation_cfop WHERE operation_id = $1 ORDER BY cfop', [id])).rows;
      expect(lines).toEqual([{ cfop: '1917', live: false }, { cfop: '1918', live: true }, { cfop: '2917', live: true }]);
      // O CFOP retirado volta a ficar livre para a mesma ou para outra operação.
      await save(client, id, { name: 'Amostra', kind: 'bonus', cfops: ['1917'] });
      expect(find(await list(client), id).cfops).toEqual(['1917']);
      // O sentido não muda depois de criada: o pedido é ignorado.
      await save(client, id, { name: 'Amostra', kind: 'bonus', direction: 'exit' });
      expect(find(await list(client), id).direction).toBe('entry');
    });
  });

  it('recusa dados inválidos, nome repetido, CFOP de outro sentido e CFOP de outra operação', async () => {
    await asUser(a.admin.id, async (client) => {
      const ok = { name: `Remessa ${tag()}`, direction: 'exit', kind: 'shipment' };
      await expectCode(client, () => save(client, null, { ...ok, name: '' }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, name: 'x'.repeat(61) }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, direction: 'lado' }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, kind: 'venda' }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, purpose: 5 }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, purpose: '1' }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, movesStock: 'sim' }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, cfops: ['591'] }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, cfops: ['4102'] }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, cfops: '5915' }), 'FA323');
      // Só a entrada atualiza custo.
      await expectCode(client, () => save(client, null, { ...ok, updatesCost: true }), 'FA323');
      await expectCode(client, () => save(client, null, { ...ok, cfops: ['5915', '1915'] }), 'FA325');
      await expectCode(client, () => save(client, null, { ...ok, direction: 'entry', cfops: ['7101'] }), 'FA325');
      // O mesmo nome vale em sentidos diferentes, não no mesmo.
      await expectCode(client, () => save(client, null, { ...ok, name: 'venda' }), 'FA324');
      await save(client, null, { ...ok, name: 'COMPRA DE MERCADORIA' });
      // 5102 já é da VENDA.
      await expectCode(client, () => save(client, null, { ...ok, cfops: ['5915', '5102'] }), 'FA326');
      const id = await save(client, null, { ...ok, cfops: ['5915'] });
      const sale = (await list(client)).operations.find((o) => o.kind === 'sale');
      await expectCode(client, () => save(client, sale.id, { name: 'VENDA', kind: 'sale', cfops: ['5102', '5915'] }), 'FA326');
      await expectCode(client, () => save(client, id, { name: 'venda', kind: 'shipment' }), 'FA324');
      await expectCode(client, () => save(client, '019a0000-0000-7000-8000-00000000ffff', ok), 'FA006');
    });
  });

  it('o banco barra CFOP de outro sentido e CFOP repetido mesmo fora da função', async () => {
    const op = (await ownerPool.query("SELECT id FROM fiscal_operation WHERE economic_group_id = $1 AND kind = 'sale'", [a.group.id])).rows[0];
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      await expectCode(client, () => client.query('INSERT INTO fiscal_operation_cfop (economic_group_id, operation_id, cfop) VALUES ($1, $2, $3)', [a.group.id, op.id, '1102']), 'FA325');
      await client.query('SAVEPOINT s');
      await expect(client.query('INSERT INTO fiscal_operation_cfop (economic_group_id, operation_id, cfop) VALUES ($1, $2, $3)', [a.group.id, op.id, '5202']))
        .rejects.toMatchObject({ constraint: 'fiscal_operation_cfop_key' });
      await client.query('ROLLBACK TO s');
      // O grupo da linha vem da operação, não de quem insere.
      const line = (await client.query('INSERT INTO fiscal_operation_cfop (economic_group_id, operation_id, cfop) VALUES ($1, $2, $3) RETURNING economic_group_id', [b.group.id, op.id, '5933'])).rows[0];
      expect(line.economic_group_id).toBe(a.group.id);
      expect((await client.query('SELECT app.fiscal_operation_for_cfop($1, $2) AS id', [a.group.id, '5933'])).rows[0].id).toBe(op.id);
      expect((await client.query('SELECT app.fiscal_operation_for_cfop($1, $2) AS id', [a.group.id, '5949'])).rows[0].id).toBeNull();
      await client.query('UPDATE fiscal_operation SET is_active = false WHERE id = $1', [op.id]);
      expect((await client.query('SELECT app.fiscal_operation_for_cfop($1, $2) AS id', [a.group.id, '5102'])).rows[0].id).toBeNull();
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });

  it('quem só consulta vê e não altera; um grupo não enxerga nem altera o outro', async () => {
    // Gravada de verdade (os testes como usuário desfazem tudo no fim).
    const id = (await ownerPool.query(
      "INSERT INTO fiscal_operation (economic_group_id, name, direction, kind) VALUES ($1, $2, 'exit', 'loss') RETURNING id",
      [a.group.id, `Perda ${tag()}`])).rows[0].id;
    await ownerPool.query('INSERT INTO fiscal_operation_cfop (economic_group_id, operation_id, cfop) VALUES ($1, $2, $3)', [a.group.id, id, '5927']);
    await asUser(viewer.id, async (client) => {
      const x = await list(client);
      expect(x.can_manage).toBe(false);
      expect(find(x, id).cfops).toEqual(['5927']);
      await expectCode(client, () => save(client, id, { name: 'Perda', kind: 'loss' }), 'FA002');
      expect((await client.query('SELECT count(*)::int AS n FROM v_fiscal_operation')).rows[0].n).toBe(x.operations.length);
    });
    await asUser(b.admin.id, async (client) => {
      const x = await list(client);
      expect(find(x, id)).toBeUndefined();
      expect(x.operations).toHaveLength(7);
      await expectCode(client, () => save(client, id, { name: 'Perda', kind: 'loss' }), 'FA006');
      // O mesmo CFOP pode estar numa operação de outro grupo.
      await save(client, null, { name: 'Perda', direction: 'exit', kind: 'loss', cfops: ['5927'] });
      expect((await client.query('SELECT count(*)::int AS n FROM v_fiscal_operation_cfop WHERE operation_id = $1', [id])).rows[0].n).toBe(0);
    });
  });
});
