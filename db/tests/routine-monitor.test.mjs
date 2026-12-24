import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Monitoramento das rotinas (0285): a rotina diária roda uma vez por dia a partir da hora marcada
// (Brasília), cada execução fica registrada com os números e só o administrador da plataforma lê.

let a;
let platform;

async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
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
const asWorker = (sql, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'routines', true)"), sql, params);
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const sql = async (text, params) => (await ownerPool.query(text, params)).rows;

// Cada teste usa uma rotina só dele, para não depender das rotinas da plataforma.
async function routine(kind = 'daily', runAt = '02:00') {
  const code = `t_${randomInt(1e9)}`;
  await sql('INSERT INTO routine (code, kind, run_at) VALUES ($1, $2, $3)', [code, kind, kind === 'daily' ? runAt : null]);
  return code;
}
// Momento do dia de hoje em Brasília (UTC-3, sem horário de verão).
const at = (clock, day = '2026-03-10') => `${day}T${clock}:00-03:00`;
const claim = async (code, trigger, now) => (await asWorker('SELECT app.routine_claim($1, $2, $3) AS id', [code, trigger, now]))[0].id;
const finish = (id, failed, counts = {}, errorCode = null, message = null) =>
  asWorker('SELECT app.routine_finish($1, $2, $3::jsonb, $4, $5)', [id, failed, JSON.stringify(counts), errorCode, message]);
const runs = (code) => sql(
  'SELECT run.* FROM routine_run run JOIN routine r ON r.id = run.routine_id WHERE r.code = $1 ORDER BY run.started_at', [code]);
const board = async (now, code = null, status = null, from = '2026-03-10', to = '2026-03-10') =>
  (await asUser(platform, 'SELECT app.routine_board($1, $2, $3, $4, $5) AS b', [from, to, code, status, now]))[0].b;

beforeAll(async () => {
  ({ a } = await createFixtures());
  const [{ id }] = await sql("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma') RETURNING id", [a.group.id]);
  await sql('INSERT INTO platform_admin (user_id) VALUES ($1)', [id]);
  platform = { id };
});
afterAll(closePools);

describe('rotina diária', () => {
  it('roda uma vez por dia a partir da hora marcada; no dia seguinte roda de novo', async () => {
    const code = await routine('daily', '02:00');
    expect(await claim(code, 'schedule', at('01:59'))).toBeNull();
    const id = await claim(code, 'schedule', at('02:00'));
    expect(id).toEqual(expect.any(String));
    // Rodando: nem a rotina nem o botão abrem outra.
    expect(await claim(code, 'schedule', at('02:05'))).toBeNull();
    expect(await claim(code, 'manual', at('02:05'))).toBeNull();
    await finish(id, false, { read: 10, changed: 3, failed: 1 });
    expect((await runs(code))[0]).toMatchObject({ status: 'ok', trigger: 'schedule', read_count: 10, changed_count: 3, failed_count: 1 });
    expect(await claim(code, 'schedule', at('09:00'))).toBeNull();
    expect(await claim(code, 'schedule', at('23:59'))).toBeNull();
    expect(await claim(code, 'schedule', at('01:00', '2026-03-11'))).toBeNull();
    const next = await claim(code, 'schedule', at('02:10', '2026-03-11'));
    expect(next).toEqual(expect.any(String));
    // Sem alteração nem recusa: rodou e não havia o que fazer.
    await finish(next, false, { read: 4, changed: 0 });
    expect((await runs(code))[1]).toMatchObject({ status: 'idle', read_count: 4, changed_count: 0, failed_count: null });
  });

  it('a API estava fora do ar na hora: roda quando volta, no mesmo dia', async () => {
    const code = await routine('daily', '02:00');
    expect(await claim(code, 'schedule', at('15:30'))).toEqual(expect.any(String));
  });

  it('"Executar agora" roda a qualquer hora e conta como a execução do dia', async () => {
    const code = await routine('daily', '03:00');
    const id = await claim(code, 'manual', at('01:00'));
    expect(id).toEqual(expect.any(String));
    await finish(id, false, { changed: 1 });
    expect((await runs(code))[0]).toMatchObject({ status: 'ok', trigger: 'manual' });
    expect(await claim(code, 'schedule', at('03:00'))).toBeNull();
    // A manual pode repetir no mesmo dia.
    expect(await claim(code, 'manual', at('03:01'))).toEqual(expect.any(String));
  });

  it('falhou: espera 30 minutos e desiste depois de 3 tentativas da rotina no dia', async () => {
    const code = await routine('daily', '02:00');
    const fail = async (clock) => {
      const id = await claim(code, 'schedule', at(clock));
      expect(id).toEqual(expect.any(String));
      await sql("UPDATE routine_run SET status = 'failed', finished_at = $2, error_code = 'FA001', message = 'Teste' WHERE id = $1", [id, at(clock)]);
    };
    await fail('02:00');
    expect(await claim(code, 'schedule', at('02:20'))).toBeNull();
    await fail('02:31');
    await fail('03:05');
    expect(await claim(code, 'schedule', at('05:00'))).toBeNull();
    // O botão continua valendo, e no dia seguinte a rotina tenta de novo.
    const manual = await claim(code, 'manual', at('05:00'));
    expect(manual).toEqual(expect.any(String));
    await finish(manual, true, {}, 'FA001', 'Teste');
    expect(await claim(code, 'schedule', at('02:00', '2026-03-11'))).toEqual(expect.any(String));
  });

  it('execução que ficou pela metade vira falha depois de 2 horas', async () => {
    const code = await routine('daily', '02:00');
    const id = await claim(code, 'schedule', at('02:00'));
    expect(await claim(code, 'schedule', at('03:59'))).toBeNull();
    expect(await claim(code, 'schedule', at('04:01'))).toEqual(expect.any(String));
    expect((await runs(code))[0]).toMatchObject({ id, status: 'failed', message: 'Interrompida.' });
  });

  it('o fechamento guarda o código do erro e corta a mensagem em 500 letras', async () => {
    const code = await routine();
    const id = await claim(code, 'manual', at('10:00'));
    await finish(id, true, { read: 2, changed: -5, failed: 'x' }, 'XX999', 'm'.repeat(700));
    const [row] = await runs(code);
    expect(row).toMatchObject({ status: 'failed', read_count: 2, changed_count: 0, failed_count: null, error_code: null });
    expect(row.message).toHaveLength(500);
    expect(row.finished_at).not.toBeNull();
    // Fechada, não fecha de novo.
    await expect(finish(id, false)).rejects.toSatisfy(hasCode('FA006'));
  });
});

describe('rotina contínua', () => {
  it('a rodada que fez alguma coisa ou falhou vira uma linha fechada; o sinal de vida fica na rotina', async () => {
    const code = await routine('continuous');
    await asWorker('SELECT app.routine_seen($1)', [code]);
    expect((await sql('SELECT last_seen_at FROM routine WHERE code = $1', [code]))[0].last_seen_at).not.toBeNull();
    expect(await runs(code)).toHaveLength(0);
    await asWorker("SELECT app.routine_record($1, now() - interval '3 seconds', false, $2::jsonb, NULL, NULL)", [code, JSON.stringify({ changed: 2, failed: 1 })]);
    await asWorker("SELECT app.routine_record($1, now(), true, '{}'::jsonb, 'FA034', 'Sem resposta')", [code]);
    const rows = await runs(code);
    expect(rows[0]).toMatchObject({ status: 'ok', trigger: 'schedule', changed_count: 2, failed_count: 1 });
    expect(rows[0].finished_at.getTime() - rows[0].started_at.getTime()).toBeGreaterThanOrEqual(2900);
    expect(rows[1]).toMatchObject({ status: 'failed', error_code: 'FA034', message: 'Sem resposta' });
    // Rotina contínua não tem execução marcada.
    await expect(claim(code, 'manual', at('10:00'))).rejects.toSatisfy(hasCode('FA005'));
  });
});

describe('tela das rotinas', () => {
  it('mostra a situação de cada rotina: feita hoje, atrasada, próxima execução e sem sinal', async () => {
    const done = await routine('daily', '02:00');
    const late = await routine('daily', '02:00');
    const waiting = await routine('daily', '23:00');
    const quiet = await routine('continuous');
    const alive = await routine('continuous');
    const id = await claim(done, 'schedule', at('02:00'));
    await finish(id, false, { read: 5, changed: 5 });
    const failed = await claim(late, 'schedule', at('02:00'));
    await finish(failed, true, {}, 'FA001', 'Teste');
    await sql('UPDATE routine SET last_seen_at = $2 WHERE code = $1', [alive, at('09:50')]);
    await sql('UPDATE routine SET last_seen_at = $2 WHERE code = $1', [quiet, at('07:30')]);
    const b = await board(at('10:00'));
    const of = (code) => b.routines.find((r) => r.code === code);
    expect(of(done)).toMatchObject({ kind: 'daily', run_at: '02:00', done_today: true, late: false, runs_today: 1, failed_today: 0 });
    expect(new Date(of(done).next_run_at).toISOString()).toBe('2026-03-11T05:00:00.000Z');
    expect(of(done).last_run).toMatchObject({ status: 'ok', changed: 5 });
    expect(of(late)).toMatchObject({ done_today: false, late: true, runs_today: 1, failed_today: 1, last_ok_at: null });
    expect(of(waiting)).toMatchObject({ done_today: false, late: false, runs_today: 0, last_run: null });
    expect(new Date(of(waiting).next_run_at).toISOString()).toBe('2026-03-11T02:00:00.000Z');
    expect(of(quiet)).toMatchObject({ kind: 'continuous', run_at: null, silent: true, next_run_at: null });
    expect(of(alive)).toMatchObject({ silent: false });
    // As rotinas da plataforma estão cadastradas, com as de manutenção de madrugada.
    expect(of('catalog_products')).toMatchObject({ kind: 'daily', run_at: '02:00' });
    expect(of('catalog_images')).toMatchObject({ kind: 'daily', run_at: '02:20' });
    expect(of('sale_mail')).toMatchObject({ kind: 'continuous' });
    expect(b.routines.filter((r) => r.kind === 'daily' && !r.code.startsWith('t_')).map((r) => r.code)).toEqual([
      'catalog_products', 'catalog_images', 'catalog_fiscal_tables', 'customer_abc', 'pdv_habits', 'scheduled_expenses', 'support_files', 'signup_purge', 'whatsapp_notices', 'sales_goals', 'weather', 'accountant_xml',
    ]);
  });

  it('lista as execuções do período, com filtro de rotina e de situação', async () => {
    const one = await routine();
    const other = await routine();
    await finish(await claim(one, 'manual', at('08:00')), false, { changed: 1 });
    await finish(await claim(one, 'manual', at('09:00')), true, {}, 'FA001', 'Teste');
    await finish(await claim(other, 'manual', at('08:30', '2026-03-09')), false, { changed: 2 });
    const mine = (b) => b.runs.filter((r) => [one, other].includes(r.code));
    expect(mine(await board(at('10:00'))).map((r) => [r.code, r.status])).toEqual([[one, 'failed'], [one, 'ok']]);
    expect(mine(await board(at('10:00'), null, 'failed'))).toHaveLength(1);
    expect((await board(at('10:00'), other, null, '2026-03-09', '2026-03-10')).runs).toMatchObject([
      { code: other, status: 'ok', trigger: 'manual', changed_count: 2, error_code: null },
    ]);
    await expect(board(at('10:00'), null, 'x')).rejects.toSatisfy(hasCode('FA005'));
    await expect(board(at('10:00'), null, null, '2026-03-10', '2026-03-09')).rejects.toSatisfy(hasCode('FA005'));
  });
});

describe('permissão', () => {
  it('só a rotina da API grava e só o administrador da plataforma lê', async () => {
    const code = await routine();
    await expect(asUser(a.admin, "SELECT app.routine_claim($1, 'manual')", [code])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(platform, "SELECT app.routine_claim($1, 'manual')", [code])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.routine_seen($1)', [code])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, "SELECT app.routine_record($1, now(), false, '{}'::jsonb, NULL, NULL)", [code])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.routine_board(NULL, NULL)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asWorker('SELECT app.routine_board(NULL, NULL)')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asWorker("SELECT app.routine_claim('nao_existe', 'manual')")).rejects.toSatisfy(hasCode('FA006'));
    await expect(asWorker("SELECT app.routine_claim($1, 'outro')", [code])).rejects.toSatisfy(hasCode('FA005'));
    // A aplicação não lê as tabelas direto.
    expect(await asUser(platform, 'SELECT * FROM v_routine')).toHaveLength(0);
    expect(await asUser(platform, 'SELECT * FROM v_routine_run')).toHaveLength(0);
  });
});
