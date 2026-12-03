import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, ownerPool, setTerminal } from './helpers.mjs';

// Descida para o PDV sem uma consulta por produto (0168). A regra do produto no escopo da filial foi
// escrita dentro de app.pdv_targets; precisa dar sempre o mesmo que app.pdv_product_in_scope, que
// continua valendo para os outros usos. Os casos de negócio (bloqueado com e sem saldo, inativo,
// outra rede, páginas) estão em pdv-sync; aqui a comparação é com tudo o que já existe no banco.

beforeAll(async () => {
  await createFixtures();
});

afterAll(closePools);

describe('descida para o PDV sem consulta por produto', () => {
  it('a lista do que desce não chama mais a regra produto por produto', async () => {
    const { rows } = await ownerPool.query(
      `SELECT p.prosrc FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'app' AND p.proname = 'pdv_targets'`,
    );
    expect(rows).toHaveLength(1);
    expect(rows[0].prosrc).not.toMatch(/AND app\.pdv_product_in_scope\(/);
  });

  it('em toda filial, os produtos que descem são os mesmos que a regra do escopo aponta', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN ISOLATION LEVEL REPEATABLE READ');
      // Toda filial com cada rede: a própria e as outras (filial de outra rede não desce nada).
      const { rows } = await client.query(
        `WITH pairs AS (
           SELECT b.id AS branch_id, g.id AS group_id
             FROM branch b CROSS JOIN LATERAL (
               SELECT c.economic_group_id AS id FROM company c WHERE c.id = b.company_id
               UNION SELECT id FROM (SELECT id FROM economic_group ORDER BY id DESC LIMIT 3) other
             ) g
         )
         SELECT pairs.branch_id, pairs.group_id,
                ARRAY(SELECT t.id FROM app.pdv_targets(pairs.branch_id, pairs.group_id, NULL, NULL, '9000000000000000000'::xid8) t
                       WHERE t.rank = 3 ORDER BY 1) AS now,
                ARRAY(SELECT s.product_id FROM product_branch_status s JOIN product p ON p.id = s.product_id AND p.deleted_at IS NULL
                       WHERE s.branch_id = pairs.branch_id AND s.deleted_at IS NULL AND p.economic_group_id = pairs.group_id
                         AND app.pdv_product_in_scope(s.product_id, pairs.branch_id) ORDER BY 1) AS reference
           FROM pairs`,
      );
      expect(rows.length).toBeGreaterThan(0);
      for (const row of rows) {
        expect(row.now, `filial ${row.branch_id}, rede ${row.group_id}`).toEqual(row.reference);
      }
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  }, 120_000);

  it('o total da primeira página é a soma do que desce em todas as páginas', async () => {
    const { rows: terminals } = await ownerPool.query(
      `SELECT id FROM terminal WHERE status = 'active' AND deleted_at IS NULL ORDER BY id DESC LIMIT 8`,
    );
    for (const terminal of terminals) {
      const client = await appPool.connect();
      try {
        await client.query('BEGIN ISOLATION LEVEL REPEATABLE READ');
        await setTerminal(client, terminal.id);
        const pull = async (until, after) =>
          (await client.query('SELECT app.pdv_pull(NULL, $1, $2, 7) AS page', [until, after])).rows[0].page;
        const first = await pull(null, null);
        const seen = new Set(first.items.map((item) => `${item.type}:${item.id}`));
        let received = first.items.length;
        let page = first;
        for (let pages = 0; page.next && pages < 400; pages += 1) {
          page = await pull(first.until, page.next);
          expect(page.total).toBeNull();
          received += page.items.length;
          for (const item of page.items) seen.add(`${item.type}:${item.id}`);
        }
        if (!page.next) {
          expect(received, `terminal ${terminal.id}`).toBe(first.total);
          // Nada repetido entre as páginas.
          expect(seen.size).toBe(first.total);
        }
      } finally {
        await client.query('ROLLBACK');
        client.release();
      }
    }
  }, 120_000);
});
