// Hábitos do PDV contra o banco real: a rotina chama o cálculo do banco com o contexto dela, uma vez
// por dia (a segunda passada do mesmo dia não faz nada), e o resultado fica registrado.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import pg from 'pg';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { PdvHabitsRefreshService } from './../src/terminals/pdv-habits.js';

describe('hábitos do PDV contra o banco real', () => {
  let app: INestApplication<App>;

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    await app.init();
  });

  afterAll(async () => {
    await app.close();
  });

  it('calcula uma vez por dia e registra a passada', async () => {
    const service = app.get(PdvHabitsRefreshService);
    const changed = await service.tick();
    expect(typeof changed).toBe('number');
    expect(await service.tick()).toBeNull();
    const pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    try {
      const { rows } = await pool.query(
        "SELECT changed_users FROM user_pdv_habit_run WHERE day = (now() AT TIME ZONE 'America/Sao_Paulo')::date AND deleted_at IS NULL",
      );
      expect(rows).toEqual([{ changed_users: changed }]);
    } finally {
      await pool.end();
    }
  });
});
