// Espera das transações abertas, para os testes da descida do PDV. Mesma espera de
// openTransactionsDone em db/tests/helpers.mjs.
import pg from 'pg';

/** Conexão da aplicação com o banco de integração, por fora da API. */
export function integrationClient(): pg.Client {
  return new pg.Client({
    host: process.env.DB_HOST ?? '127.0.0.1',
    port: Number(process.env.DB_PORT ?? 5432),
    user: 'farmaerp_app',
    password: process.env.FARMAERP_APP_PASSWORD,
    database: 'farmaerp_integration',
  });
}

/**
 * Espera terminar toda transação que já estava aberta no servidor. O cursor da descida do PDV
 * (app.pdv_pull) para na transação aberta mais antiga: enquanto houver uma anterior à mudança (até
 * de outro banco do mesmo servidor, como um autoanalyze), a mudança fica para a descida seguinte. O
 * PDV repete a descida; o teste que confere logo depois de gravar espera aqui.
 */
export async function openTransactionsDone(client: pg.Client, timeoutMs = 15_000): Promise<void> {
  // Número acima de todos os já dados: quando o xmin passar dele, as anteriores terminaram.
  const { mark } = (await client.query<{ mark: string }>('SELECT pg_current_xact_id()::text AS mark')).rows[0];
  const limit = Date.now() + timeoutMs;
  for (;;) {
    const { rows } = await client.query<{ done: boolean }>('SELECT pg_snapshot_xmin(pg_current_snapshot()) > $1::xid8 AS done', [mark]);
    if (rows[0].done) return;
    if (Date.now() > limit) throw new Error(`Há transação aberta há mais de ${timeoutMs} ms segurando o cursor da descida.`);
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}
