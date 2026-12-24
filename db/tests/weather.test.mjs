import { randomBytes } from 'node:crypto';
import { beforeAll, afterAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Clima por filial: lista de estações, dias, escolha da estação mais próxima com dado e o quadro do
// painel. As estações do teste ficam no meio do Atlântico, longe de qualquer filial de outro teste.

let a;
let b;
let today;
const run = randomBytes(2).toString('hex').toUpperCase();
const code = (n) => `T${run}${n}`;
const day = (back) => {
  const d = new Date(`${today}T12:00:00Z`);
  d.setUTCDate(d.getUTCDate() - back);
  return d.toISOString().slice(0, 10);
};
async function committed(setup, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const value = (sql, params) => async (c) => (await c.query(sql, params)).rows[0]?.x;
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), value(sql, params));
const asWorker = (worker, sql, params = []) =>
  committed((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), value(sql, params));
const putStations = (rows, worker = 'weather') => asWorker(worker, 'SELECT app.weather_put_stations($1::jsonb) AS x', [JSON.stringify(rows)]);
const putDays = (station, rows) => asWorker('weather', 'SELECT app.weather_put_days($1, $2::jsonb) AS x', [station, JSON.stringify(rows)]);
const wanted = async () => (await asWorker('weather', 'SELECT app.weather_wanted(now()) AS x')).filter((w) => w.code.startsWith(`T${run}`));
const board = (user, from, to, filters = {}) =>
  asUser(user, 'SELECT app.dashboard_weather($1::date, $2::date, $3::jsonb) AS x', [from, to, JSON.stringify(filters)]);
const station = (n, latitude, extra = {}) => ({ code: code(n), name: `Estação ${n}`, state: 'PR', latitude: String(latitude), longitude: '-20.0', operating: true, ...extra });
// Enchimento: a lista do INMET tem centenas de estações; a função ignora lista quase vazia.
const fillers = Array.from({ length: 55 }, (_, i) => station(`F${i}`, 10 + i * 0.5));
const stations = () => [
  station('A', -40.045), // a 5 km da filial 1
  station('B', -40.18), // a 20 km
  station('C', -40.54), // a 60 km
  station('D', -41.2), // a 133 km: quarta, fica de fora
  station('X', -40.01, { operating: false }), // a mais próxima, mas em pane
  station('E', -45.09), // a 10 km da filial 2
  ...fillers,
];

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  today = (await ownerPool.query("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
  await ownerPool.query('UPDATE branch SET latitude = -40, longitude = -20, attendance_radius_m = 100 WHERE id = $1', [a.branch1.id]);
  // Estações de outros testes (ou de rodadas anteriores) saem de cena: a lista nova as desligaria e mudaria a contagem.
  await ownerPool.query('UPDATE weather_station SET operating = false WHERE operating');
});
afterAll(closePools);

describe('clima por filial', () => {
  it('só a rotina do clima grava estações e dias', async () => {
    await expect(asUser(a.admin, 'SELECT app.weather_put_stations($1::jsonb) AS x', ['[]'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(putStations([], 'routines')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.weather_wanted(now()) AS x')).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, "SELECT app.weather_put_days('A807', '[]'::jsonb) AS x")).rejects.toSatisfy(hasCode('FA002'));
    await expect(putStations({ code: 'A807' })).rejects.toSatisfy(hasCode('FA005'));
    // A aplicação não lê as tabelas direto.
    const direct = await committed((c) => setUser(c, a.admin.id), async (c) => (await c.query('SELECT count(*)::int AS n FROM v_weather_station')).rows[0].n);
    expect(direct).toBe(0);
  });

  it('grava a lista de estações, pula a linha ilegível e pede os dias das estações em uso', async () => {
    const first = await putStations([
      ...stations(),
      { code: 'x', name: 'Código curto', latitude: '-40', longitude: '-20' },
      { code: code('Z'), name: 'Sem coordenada', latitude: 'abc', longitude: '-20' },
      'lixo',
    ]);
    expect(first).toEqual({ read: 61, changed: 61 });
    // De novo, igual: nada muda.
    expect(await putStations(stations())).toEqual({ read: 61, changed: 0 });
    const saved = (await ownerPool.query('SELECT name, state, latitude::float8 AS latitude, operating, version::int AS version FROM weather_station WHERE code = $1', [code('A')])).rows[0];
    expect(saved).toEqual({ name: 'ESTAÇÃO A', state: 'PR', latitude: -40.045, operating: true, version: 1 });
    // As 3 operantes mais próximas da filial 1, dos últimos 90 dias até ontem.
    expect(await wanted()).toEqual(['A', 'B', 'C'].map((n) => ({ code: code(n), from: day(90), to: day(1) })));
  });

  it('grava os dias, arredonda, descarta a medida impossível e não repete', async () => {
    const result = await putDays(code('A'), [
      { day: day(3), rain_mm: '12.34', temp_min: '15.25', temp_avg: '20', temp_max: '27.96' },
      { day: day(4), rain_mm: '-5', temp_min: '99', temp_avg: '18.5', temp_max: null }, // só a média vale
      { day: day(5), rain_mm: null, temp_min: 'x', temp_avg: null, temp_max: null }, // nada vale: pulado
      { day: day(-2), rain_mm: '1', temp_min: '1', temp_avg: '1', temp_max: '1' }, // futuro: pulado
      { day: '2026-13-40', rain_mm: '1' },
    ]);
    expect(result).toEqual({ read: 2, changed: 2 });
    const rows = (await ownerPool.query(
      `SELECT d.day::text AS day, d.rain_mm::float8 AS rain, d.temp_min::float8 AS tmin, d.temp_avg::float8 AS tavg, d.temp_max::float8 AS tmax
         FROM weather_day d JOIN weather_station s ON s.id = d.weather_station_id WHERE s.code = $1 ORDER BY d.day`, [code('A')])).rows;
    expect(rows).toEqual([
      { day: day(4), rain: null, tmin: null, tavg: 18.5, tmax: null },
      { day: day(3), rain: 12.3, tmin: 15.3, tavg: 20, tmax: 28 },
    ]);
    expect(await putDays(code('A'), [{ day: day(3), rain_mm: '12.34', temp_min: '15.25', temp_avg: '20', temp_max: '27.96' }])).toEqual({ read: 1, changed: 0 });
    // O INMET completou o dia depois: a linha é corrigida, não duplicada.
    expect(await putDays(code('A'), [{ day: day(3), rain_mm: '14', temp_min: '15.25', temp_avg: '20', temp_max: '27.96' }])).toEqual({ read: 1, changed: 1 });
    await expect(putDays('NAOEXISTE', [])).rejects.toSatisfy(hasCode('FA006'));
    // Daqui em diante só pede do último dia gravado menos 2.
    expect((await wanted()).find((w) => w.code === code('A'))).toEqual({ code: code('A'), from: day(5), to: day(1) });
  });

  it('no painel, cada dia vale a estação mais próxima com dado e a média das filiais', async () => {
    await putDays(code('B'), [
      { day: day(3), rain_mm: '99', temp_min: '1', temp_avg: '2', temp_max: '3' }, // a estação A está mais perto
      { day: day(2), rain_mm: '0', temp_min: '10', temp_avg: '16', temp_max: '22' },
    ]);
    // Estação fora das 3 da filial não entra, mesmo com dado.
    await putDays(code('D'), [{ day: day(1), rain_mm: '50', temp_min: '5', temp_avg: '6', temp_max: '7' }]);
    let data = await board(a.admin, day(5), today);
    expect(data.days).toEqual([
      { day: day(4), rain_mm: null, temp_min: null, temp_avg: 18.5, temp_max: null, branches: 1 },
      { day: day(3), rain_mm: 14, temp_min: 15.3, temp_avg: 20, temp_max: 28, branches: 1 },
      { day: day(2), rain_mm: 0, temp_min: 10, temp_avg: 16, temp_max: 22, branches: 1 },
    ]);
    expect(data.sources).toEqual([{ branch_id: a.branch1.id, branch: a.branch1.name, station: 'ESTAÇÃO A', state: 'PR', distance_km: 5 }]);
    expect(data.missing.find((m) => m.branch_id === a.branch2.id)).toMatchObject({ reason: 'location' });

    // A filial 2 ganha localização e clima: o dia vira a média das duas.
    await ownerPool.query('UPDATE branch SET latitude = -45, longitude = -20, attendance_radius_m = 100 WHERE id = $1', [a.branch2.id]);
    await putDays(code('E'), [{ day: day(2), rain_mm: '10', temp_min: '12', temp_avg: '18', temp_max: '30' }]);
    data = await board(a.admin, day(5), today);
    expect(data.days.find((d) => d.day === day(2))).toEqual({ day: day(2), rain_mm: 5, temp_min: 11, temp_avg: 17, temp_max: 26, branches: 2 });
    expect(data.sources.map((s) => s.station).sort()).toEqual(['ESTAÇÃO A', 'ESTAÇÃO E']);
    expect(data.missing.some((m) => m.branch_id === a.branch2.id)).toBe(false);
    // Filtro de filial.
    data = await board(a.admin, day(5), today, { branch: a.branch2.id });
    expect(data.days).toEqual([{ day: day(2), rain_mm: 10, temp_min: 12, temp_avg: 18, temp_max: 30, branches: 1 }]);

    // Filial com localização, mas sem estação a 150 km.
    await ownerPool.query('UPDATE branch SET latitude = -55, longitude = -20 WHERE id = $1', [a.branch2.id]);
    data = await board(a.admin, day(5), today);
    expect(data.missing.find((m) => m.branch_id === a.branch2.id)).toMatchObject({ reason: 'station' });
  });

  it('respeita a permissão de vendas, o grupo e o período', async () => {
    await expect(board(a.noBranchUser, day(5), today)).rejects.toSatisfy(hasCode('FA002'));
    await expect(board(a.admin, today, day(5))).rejects.toSatisfy(hasCode('FA005'));
    await expect(board(a.admin, day(500), today)).rejects.toSatisfy(hasCode('FA005'));
    await expect(board(a.admin, day(5), today, { branch: 'x' })).rejects.toSatisfy(hasCode('FA005'));
    // Outro grupo não vê a filial deste, nem pelo filtro.
    await expect(board(b.admin, day(5), today, { branch: a.branch1.id })).rejects.toSatisfy(hasCode('FA002'));
    const other = await board(b.admin, day(5), today);
    expect(other.days).toEqual([]);
    expect(other.sources).toEqual([]);
  });

  it('pacote anual: pede só as estações que ainda não leram esta versão', async () => {
    const wantedOf = async (year, etag) =>
      (await asWorker('weather', 'SELECT app.weather_archive_wanted($1, $2) AS x', [year, etag])).filter((c) => c.startsWith(`T${run}`));
    const done = (year, station, etag) => asWorker('weather', 'SELECT app.weather_archive_done($1, $2, $3) AS x', [year, station, etag]);
    expect(await wantedOf(2026, 'v1')).toEqual([code('A'), code('B'), code('C')]);
    await done(2026, code('A'), 'v1');
    await done(2026, code('A'), 'v1'); // repetir não duplica
    expect(await wantedOf(2026, 'v1')).toEqual([code('B'), code('C')]);
    // Outro ano e outra versão do mesmo ano pedem a estação de novo.
    expect(await wantedOf(2025, 'v1')).toEqual([code('A'), code('B'), code('C')]);
    expect(await wantedOf(2026, 'v2')).toEqual([code('A'), code('B'), code('C')]);
    await done(2026, code('A'), 'v2');
    expect(await wantedOf(2026, 'v2')).toEqual([code('B'), code('C')]);
    const rows = (await ownerPool.query(
      'SELECT l.year, l.etag, l.version::int AS version FROM weather_archive_load l JOIN weather_station s ON s.id = l.weather_station_id WHERE s.code = $1', [code('A')])).rows;
    expect(rows).toEqual([{ year: 2026, etag: 'v2', version: 2 }]);
    await expect(asUser(a.admin, "SELECT app.weather_archive_wanted(2026, 'v1') AS x")).rejects.toSatisfy(hasCode('FA002'));
    await expect(done(2026, 'NAOEXISTE', 'v1')).rejects.toSatisfy(hasCode('FA006'));
    await expect(done(1990, code('A'), 'v1')).rejects.toSatisfy(hasCode('FA005'));
    await expect(done(2026, code('A'), '')).rejects.toSatisfy(hasCode('FA005'));
  });

  it('estação que saiu da lista ou entrou em pane deixa de ser usada, sem perder o histórico', async () => {
    const list = stations().filter((s) => s.code !== code('A')).map((s) => (s.code === code('B') ? { ...s, operating: false } : s));
    expect(await putStations(list)).toEqual({ read: 60, changed: 2 });
    expect((await wanted()).map((w) => w.code)).toEqual([code('C'), code('D')]);
    const kept = (await ownerPool.query(
      'SELECT s.operating, s.deleted_at, count(d.id)::int AS days FROM weather_station s JOIN weather_day d ON d.weather_station_id = s.id WHERE s.code = $1 GROUP BY s.id', [code('A')])).rows[0];
    expect(kept).toEqual({ operating: false, deleted_at: null, days: 2 });
    // Resposta quase vazia do INMET não desliga as estações.
    expect(await putStations([station('C', -40.54)])).toEqual({ read: 1, changed: 0 });
    expect((await wanted()).map((w) => w.code)).toEqual([code('C'), code('D')]);
  });
});
