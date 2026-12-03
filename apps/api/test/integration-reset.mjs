// Antes de cada arquivo de teste, troca o banco de integração por uma cópia nova do banco-modelo.
// Sem isso, o que um arquivo grava (lotes, filiais, cadastro fiscal) muda o resultado dos outros,
// e a ordem dos arquivos não é fixa: o Vitest reordena pelo tamanho e pela duração da última vez.
import { join } from 'node:path';
import pg from 'pg';
import { beforeAll } from 'vitest';

const DATABASE = 'farmaerp_integration';
const TEMPLATE = 'farmaerp_integration_template';

beforeAll(async () => {
  try {
    process.loadEnvFile(join(import.meta.dirname, '..', '..', '..', '.env'));
  } catch {
    // Sem arquivo .env, valem as variáveis do ambiente.
  }
  const client = new pg.Client({
    host: process.env.DB_HOST ?? '127.0.0.1',
    port: Number(process.env.DB_PORT ?? 5432),
    user: 'postgres',
    password: process.env.POSTGRES_PASSWORD,
    database: 'postgres',
  });
  await client.connect();
  try {
    await client.query(`DROP DATABASE IF EXISTS ${DATABASE} WITH (FORCE)`);
    await client.query(`CREATE DATABASE ${DATABASE} TEMPLATE ${TEMPLATE}`);
  } finally {
    await client.end();
  }
});
