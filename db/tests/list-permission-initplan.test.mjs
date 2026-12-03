import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { closePools, createFixtures, ownerPool, setUser } from './helpers.mjs';

// Listagens sem conferência de permissão linha a linha (0167). A troca foi só da forma de perguntar
// "o usuário tem a permissão nesta filial?"; cada listagem precisa devolver exatamente o que devolvia.

// Listagem e como chamá-la: sem argumento, com filtros vazios ou para cada registro de uma tabela.
const LISTS = {
  list_sales: ['()'],
  list_returns: ['()'],
  list_quotes: ['()'],
  list_cash_sessions: ['()'],
  list_fiscal_documents: ['()'],
  list_fiscal_voids: ['()'],
  list_imported_sales: ['()'],
  list_controlled_dispensings: ['()'],
  list_pdv_auth_events: ['()'],
  list_purchase_summaries: ['()'],
  list_stock_counts: ['()'],
  list_supervisor_releases: ['()'],
  list_sync_conflicts: ['()'],
  fiscal_number_gaps: ['()'],
  flow_order_rejections: ['()'],
  purchase_entry_panel: ['()'],
  purchase_key_requests: ['()'],
  purchase_corrections: ['(true)', '(false)'],
  terminal_sync_lag: ['(NULL)'],
  payables: ["('{}'::jsonb)"],
  pbm_authorizations: ['(NULL, NULL, NULL)'],
  transfer_nfes: [{ table: 'central_nfe', array: true }],
  customer_abc_curves: [{ table: 'customer' }],
  sale_emails: [{ table: 'sale' }],
  stock_count_items: [{ table: 'stock_count' }],
  purchase_invoice_returns: [{ table: 'purchase_invoice' }],
  purchase_invoice_return_nfes: [{ table: 'purchase_invoice' }],
};

const PER_ROW = /has_permission\('[a-z_.]+'(::text)?,\s*[A-Za-z_][A-Za-z_0-9]*\.branch_id\)/;
const ONCE = /([A-Za-z_][A-Za-z_0-9]*)\.branch_id = ANY \(\(SELECT app\.permitted_branch_ids\('([a-z_.]+)'\)\)::uuid\[\]\)/g;

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});

afterAll(closePools);

describe('listagens sem conferência de permissão linha a linha', () => {
  it('as listagens trocadas não chamam mais a permissão para cada linha', async () => {
    const { rows } = await ownerPool.query(
      `SELECT p.proname, p.prosrc FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'app' AND p.proname = ANY ($1)`,
      [Object.keys(LISTS)],
    );
    expect(rows.map((row) => row.proname).sort()).toEqual(Object.keys(LISTS).sort());
    for (const row of rows) {
      expect(PER_ROW.test(row.prosrc), row.proname).toBe(false);
      expect(row.prosrc, row.proname).toContain('(SELECT app.permitted_branch_ids(');
      expect(/= app\.current_user_group\(\)/.test(row.prosrc), row.proname).toBe(false);
    }
  });

  it('cada listagem devolve o mesmo que devolvia com a conferência linha a linha, para todo usuário', async () => {
    const client = await ownerPool.connect();
    try {
      // Uma fotografia só do banco: outros testes gravando ao mesmo tempo não mudam a comparação.
      await client.query('BEGIN ISOLATION LEVEL REPEATABLE READ');
      const { rows: functions } = await client.query(
        `SELECT p.proname, pg_get_functiondef(p.oid) AS definition FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
          WHERE n.nspname = 'app' AND p.proname = ANY ($1)`,
        [Object.keys(LISTS)],
      );
      // A forma anterior de cada listagem, com outro nome, só dentro desta transação.
      for (const fn of functions) {
        const previous = fn.definition
          .replace(`FUNCTION app.${fn.proname}(`, `FUNCTION app.zz_previous_${fn.proname}(`)
          .replace(ONCE, (_, alias, code) => `app.has_permission('${code}', ${alias}.branch_id)`);
        expect(PER_ROW.test(previous), fn.proname).toBe(true);
        expect(previous, fn.proname).not.toContain('permitted_branch_ids');
        await client.query(previous);
      }
      const { rows: users } = await client.query(
        `SELECT id FROM user_account WHERE id = ANY ($1)
         UNION
         (SELECT DISTINCT u.id FROM user_account u JOIN user_role r ON r.user_id = u.id ORDER BY 1 DESC LIMIT 60)`,
        [[a.admin, a.secondAdmin, a.oneBranchUser, a.twoBranchesUser, a.noBranchUser, b.admin, b.oneBranchUser].map((user) => user.id)],
      );
      let compared = 0;
      for (const [name, calls] of Object.entries(LISTS)) {
        for (const call of calls) {
          const from = (prefix) =>
            typeof call === 'string'
              ? `app.${prefix}${name}${call} t`
              : call.array
                ? `app.${prefix}${name}((SELECT pg_catalog.array_agg(id) FROM (SELECT id FROM public.${call.table} ORDER BY id DESC LIMIT 40) x)) t`
                : `(SELECT id FROM public.${call.table} ORDER BY id DESC LIMIT 15) x, LATERAL app.${prefix}${name}(x.id) t`;
          const sql = (prefix) =>
            `SELECT count(*)::int AS n, md5(coalesce(string_agg(t::text, E'\\n' ORDER BY t::text), '')) AS hash FROM ${from(prefix)}`;
          for (const user of users) {
            await setUser(client, user.id);
            const now = (await client.query(sql(''))).rows[0];
            const before = (await client.query(sql('zz_previous_'))).rows[0];
            expect(now, `${name} para o usuário ${user.id}`).toEqual(before);
            compared += 1;
          }
        }
      }
      expect(compared).toBeGreaterThan(Object.keys(LISTS).length * 7 - 1);
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  }, 120_000);
});
