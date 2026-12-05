import { readFileSync } from 'node:fs';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Indicador de lucratividade do item: faixas por filial (desligado por padrão), a conta pura
// conferida pelos casos compartilhados com o PDV, a permissão e a descida para o caixa.

const cases = JSON.parse(readFileSync(new URL('../../packages/margin-cases/cases.json', import.meta.url), 'utf8'));

let a;
let b;
async function as(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const setBands = (user, branch, blue, green, yellow) =>
  as(user, 'SELECT app.set_branch_profit_bands($1, $2, $3, $4)', [branch.id, blue, green, yellow]);
const bandsOf = async (branch) =>
  (await ownerPool.query('SELECT profit_blue_percent AS blue, profit_green_percent AS green, profit_yellow_percent AS yellow FROM branch WHERE id = $1', [branch.id])).rows[0];
const fiscal = async (branch, terminal) =>
  (await ownerPool.query('SELECT app.pdv_fiscal_data($1, $2) AS r', [branch.id, terminal.id])).rows[0].r;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

describe('cor da lucratividade (conta pura)', () => {
  it.each(cases.profit_band)('$name', async (c) => {
    const { rows } = await ownerPool.query('SELECT app.profit_band($1, $2, $3, $4, $5) AS band', [
      c.price, c.cost, c.bands?.blue ?? null, c.bands?.green ?? null, c.bands?.yellow ?? null,
    ]);
    expect(rows[0].band).toBe(c.expected);
  });
});

describe('faixas da lucratividade por filial', () => {
  it('nasce desligado; o administrador liga, muda e desliga; o caixa recebe as faixas', async () => {
    expect(await bandsOf(a.branch1)).toEqual({ blue: null, green: null, yellow: null });
    expect((await fiscal(a.branch1, a.terminal1)).profit_bands).toBeNull();

    await setBands(a.admin, a.branch1, 40, 25.5, 10);
    expect(await bandsOf(a.branch1)).toEqual({ blue: '40.00', green: '25.50', yellow: '10.00' });
    expect((await fiscal(a.branch1, a.terminal1)).profit_bands).toEqual({ blue: 40, green: 25.5, yellow: 10 });
    // A outra filial segue desligada: o parâmetro é de cada uma.
    expect((await fiscal(a.branch2, a.terminal2)).profit_bands).toBeNull();

    await setBands(a.admin, a.branch1, null, null, null);
    expect(await bandsOf(a.branch1)).toEqual({ blue: null, green: null, yellow: null });
  });

  it('recusa faixas fora de ordem, incompletas, fora do limite ou com mais de duas casas', async () => {
    for (const [blue, green, yellow] of [
      [25, 40, 10], [40, 25, 25], [40, 40, 10], [40, 25, 0], [100, 25, 10], [40, 25, null], [null, 25, 10], [40.001, 25, 10], [40, 25, -1],
    ]) {
      await expect(setBands(a.admin, a.branch1, blue, green, yellow)).rejects.toSatisfy(hasCode('FA562'));
    }
    // Por fora da função, a tabela também recusa.
    await expect(ownerPool.query('UPDATE branch SET profit_blue_percent = 10, profit_green_percent = 20, profit_yellow_percent = 30 WHERE id = $1', [a.branch1.id]))
      .rejects.toMatchObject({ constraint: 'branch_profit_bands_check' });
    expect(await bandsOf(a.branch1)).toEqual({ blue: null, green: null, yellow: null });
  });

  it('só quem administra a estrutura da filial muda; de outro grupo, não', async () => {
    await expect(setBands(a.operator ?? a.secondAdmin, b.branch1, 40, 25, 10)).rejects.toSatisfy((error) => hasCode('FA002')(error) || hasCode('FA006')(error));
    await expect(setBands(b.admin, a.branch1, 40, 25, 10)).rejects.toSatisfy((error) => hasCode('FA002')(error) || hasCode('FA006')(error));
    expect(await bandsOf(a.branch1)).toEqual({ blue: null, green: null, yellow: null });
  });
});

describe('permissão de ver a cor', () => {
  it('todos os perfis que já existem têm; os de um grupo novo também', async () => {
    const { rows } = await ownerPool.query(
      `SELECT r.name, EXISTS (
                SELECT 1 FROM role_permission rp JOIN permission p ON p.id = rp.permission_id
                 WHERE rp.role_id = r.id AND rp.deleted_at IS NULL AND p.code = 'pdv.profit_indicator') AS has
         FROM role r WHERE r.economic_group_id = $1 AND r.deleted_at IS NULL AND r.system_key IS NULL ORDER BY r.name`, [a.group.id],
    );
    expect(rows.map((row) => row.name)).toEqual(expect.arrayContaining(['Balconista', 'Farmacêutico', 'Gerente', 'Operador de caixa']));
    // Os perfis padrão do grupo (o grupo do teste nasce pela mesma função dos grupos novos).
    const standard = ['Balconista', 'Farmacêutico', 'Gerente', 'Operador de caixa'];
    expect(rows.filter((row) => standard.includes(row.name) && !row.has)).toEqual([]);
    // O Administrador pode tudo.
    expect((await ownerPool.query("SELECT app.user_has_permission($1, 'pdv.profit_indicator', $2) AS ok", [a.admin.id, a.branch1.id])).rows[0].ok).toBe(true);
  });
});
