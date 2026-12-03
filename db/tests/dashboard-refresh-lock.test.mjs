import { afterAll, describe, expect, it } from 'vitest';
import { appPool, closePools } from './helpers.mjs';

// Atualização do painel uma por vez (0169): com outra em andamento, a função sai sem atualizar.

const WORKER = "SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dashboard', true)";

afterAll(closePools);

describe('atualização do painel uma por vez', () => {
  it('com outra em andamento, devolve NULL na hora; depois que ela termina, volta a atualizar', async () => {
    const first = await appPool.connect();
    const second = await appPool.connect();
    try {
      await first.query('BEGIN');
      await first.query(WORKER);
      const done = (await first.query('SELECT app.refresh_dashboard() AS at')).rows[0].at;
      expect(done).toBeInstanceOf(Date);
      const before = (await first.query('SELECT count(*)::int AS n FROM v_dashboard_refresh')).rows[0].n;

      // A primeira ainda não confirmou: a segunda não espera nem refaz.
      await second.query('BEGIN');
      await second.query(WORKER);
      const started = Date.now();
      expect((await second.query('SELECT app.refresh_dashboard() AS at')).rows[0].at).toBeNull();
      expect(Date.now() - started).toBeLessThan(2000);
      await second.query('COMMIT');

      await first.query('COMMIT');
      const count = async () => (await second.query('SELECT count(*)::int AS n FROM v_dashboard_refresh')).rows[0].n;
      // Só a atualização que rodou ficou registrada.
      expect(await count()).toBe(before);

      await second.query('BEGIN');
      await second.query(WORKER);
      expect((await second.query('SELECT app.refresh_dashboard() AS at')).rows[0].at).toBeInstanceOf(Date);
      await second.query('COMMIT');
      expect(await count()).toBe(before + 1);
    } finally {
      await first.query('ROLLBACK').catch(() => {});
      await second.query('ROLLBACK').catch(() => {});
      first.release();
      second.release();
    }
  }, 60_000);

  it('continua só para a rotina', async () => {
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await expect(client.query('SELECT app.refresh_dashboard()')).rejects.toMatchObject({ code: 'FA002' });
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
