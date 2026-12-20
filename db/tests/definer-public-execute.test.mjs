import { afterAll, describe, expect, it } from 'vitest';
import { closePools, ownerPool } from './helpers.mjs';

// Segurança: função SECURITY DEFINER passa por cima da RLS. Se ficar com EXECUTE para PUBLIC (o padrão
// do Postgres quando ninguém revoga), qualquer papel do banco, inclusive o da API, chama a função e lê
// ou altera dados de outro grupo só com o UUID. Toda função definer do schema app precisa de REVOKE ...
// FROM PUBLIC e GRANT só a quem usa.

afterAll(closePools);

describe('funções SECURITY DEFINER do schema app', () => {
  it('nenhuma pode ser executada por PUBLIC', async () => {
    const { rows } = await ownerPool.query(`
      SELECT p.oid::regprocedure::text AS function
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname = 'app' AND p.prosecdef
         AND p.prokind = 'f'
         AND pg_catalog.has_function_privilege('public', p.oid, 'EXECUTE')
       ORDER BY 1`);
    expect(rows.map((row) => row.function)).toEqual([]);
  });

  it('a função de contexto da nota sem checagem de grupo não existe mais', async () => {
    const { rows } = await ownerPool.query(`SELECT to_regprocedure('app.fiscal_document_context(uuid)') AS fn`);
    expect(rows[0].fn).toBeNull();
  });
});
