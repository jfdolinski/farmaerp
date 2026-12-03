// Conferência da sessão e do terminal numa ida só ao banco (DatabaseService.callOnce).
// Requer o PostgreSQL local com migrations e seed aplicados.
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import { DatabaseService } from './../src/database.service.js';

try {
  process.loadEnvFile(join(import.meta.dirname, '..', '..', '..', '.env'));
} catch {
  // Sem arquivo .env, valem as variáveis do ambiente.
}

describe('chamada numa ida só ao banco', () => {
  let database: DatabaseService;

  beforeAll(() => {
    database = new DatabaseService();
  });

  afterAll(async () => {
    await database.onModuleDestroy();
  });

  /** A mesma chamada como era antes: abrir, chamar e confirmar em idas separadas. */
  const before = <T>(sql: string, params: string[]) =>
    database.withContext(async (client) => (await client.query<{ result: T }>(sql, params)).rows[0].result);

  it('devolve o mesmo que a chamada em três idas', async () => {
    // Sessão e terminal de verdade passam por aqui em todos os testes de integração com login;
    // este confere a resposta para quem não existe.
    const unknown = randomUUID();
    expect(await database.callOnce('app.terminal_auth_info', [unknown])).toBeNull();
    expect(await before('SELECT app.terminal_auth_info($1) AS result', [unknown])).toBeNull();
    expect(await database.callOnce('app.validate_session', ['0'.repeat(64)])).toBeNull();
    expect(await before('SELECT app.validate_session($1) AS result', ['0'.repeat(64)])).toBeNull();
  });

  it('o argumento é sempre dado, nunca comando', async () => {
    for (const text of ["'; SELECT pg_sleep(5); --", "a'b", 'a\\b', "\\'; ROLLBACK; --", '$1', '']) {
      expect(await database.callOnce('app.validate_session', [text])).toBeNull();
    }
    await expect(database.callOnce("app.validate_session('x'); SELECT pg_sleep", ['1'])).rejects.toThrow('Função inválida');
    await expect(database.callOnce('pg_catalog.pg_sleep', ['1'])).rejects.toThrow('Função inválida');
  });

  it('erro no meio desfaz a transação e devolve a conexão em bom estado', async () => {
    // Mais vezes do que há conexões: se alguma voltasse com a transação aberta ou não voltasse, falharia.
    for (let index = 0; index < 60; index += 1) {
      await expect(database.callOnce('app.terminal_auth_info', ['não é um identificador'])).rejects.toMatchObject({ code: '22P02' });
    }
    expect(await database.callOnce('app.terminal_auth_info', [randomUUID()])).toBeNull();
    const state = await database.withContext(async (client) => (await client.query('SELECT 1 AS ok')).rows[0].ok);
    expect(state).toBe(1);
  });

  it('é mais rápida que a chamada em três idas', async () => {
    const id = randomUUID();
    const time = async (run: () => Promise<unknown>) => {
      await run();
      const start = process.hrtime.bigint();
      for (let index = 0; index < 300; index += 1) await run();
      return Number(process.hrtime.bigint() - start) / 300 / 1000;
    };
    const three = await time(() => before('SELECT app.terminal_auth_info($1) AS result', [id]));
    const one = await time(() => database.callOnce('app.terminal_auth_info', [id]));
    console.log(`conferência do terminal: ${three.toFixed(0)} µs em três idas, ${one.toFixed(0)} µs numa ida`);
    expect(one).toBeLessThan(three);
  });
});
