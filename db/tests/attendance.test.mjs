import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Comparecimento por geolocalização: a filial tem um ponto e um raio; a presença só é gravada
// dentro do raio de uma filial em que a pessoa está habilitada. Não guarda a posição da pessoa.

let a;
let b;
let worker;
let manager;
let outsider;
const tag = () => randomBytes(4).toString('hex');
// Ponto da filial 1 (Av. Paulista) e deslocamentos: 0,0005° de latitude ≈ 56 m.
const LAT = -23.561414;
const LON = -46.655881;
const near = { latitude: LAT + 0.0005, longitude: LON, accuracy: 12 };
const far = { latitude: LAT + 0.005, longitude: LON, accuracy: 12 };

async function as(user, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, user.id);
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
const register = async (user, data) => (await as(user, 'SELECT app.register_attendance($1::jsonb) AS r', [JSON.stringify(data)]))[0].r;
const setLocation = (user, branch, lat, lon, radius) => as(user, 'SELECT app.set_branch_location($1, $2, $3, $4)', [branch.id, lat, lon, radius]);
const report = async (user, branch = null, day = null) => (await as(user, 'SELECT app.attendance_report($1, $2) AS r', [branch, day]))[0].r;
const mine = async (user) => (await as(user, 'SELECT app.my_attendance() AS r'))[0].r.entries;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const roleOf = async (name) => (await ownerPool.query('SELECT id FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, name])).rows[0].id;
  const person = async (name, role, branch = a.branch1) => {
    const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, name])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, await roleOf(role), branch.id]);
    return user;
  };
  worker = await person(`Balconista presença ${tag()}`, 'BALCONISTA');
  manager = await person(`Gerente presença ${tag()}`, 'GERENTE');
  outsider = await person(`Balconista de outra loja ${tag()}`, 'BALCONISTA', a.branch2);
});

afterAll(closePools);

describe('localização da filial', () => {
  it('só quem administra a estrutura define; valores fora da faixa são recusados', async () => {
    await expect(setLocation(manager, a.branch1, LAT, LON, 100)).rejects.toSatisfy(hasCode('FA002'));
    await expect(setLocation(a.admin, a.branch1, LAT, LON, 20)).rejects.toSatisfy(hasCode('FA548'));
    await expect(setLocation(a.admin, a.branch1, LAT, LON, 1001)).rejects.toSatisfy(hasCode('FA548'));
    await expect(setLocation(a.admin, a.branch1, 91, LON, 100)).rejects.toSatisfy(hasCode('FA548'));
    await expect(setLocation(a.admin, a.branch1, LAT, null, 100)).rejects.toSatisfy(hasCode('FA548'));
    await expect(setLocation(b.admin, a.branch1, LAT, LON, 100)).rejects.toSatisfy(hasCode('FA006'));
    await expect(ownerPool.query('UPDATE branch SET latitude = 10 WHERE id = $1', [a.branch1.id])).rejects.toMatchObject({ constraint: 'branch_location_check' });
  });

  it('sem nenhuma filial com localização, a presença é recusada', async () => {
    await expect(register(worker, near)).rejects.toSatisfy(hasCode('FA550'));
    await setLocation(a.admin, a.branch1, LAT, LON, 100);
    const saved = await ownerPool.query('SELECT latitude::float8 AS lat, longitude::float8 AS lon, attendance_radius_m AS r FROM branch WHERE id = $1', [a.branch1.id]);
    expect(saved.rows[0]).toEqual({ lat: LAT, lon: LON, r: 100 });
    // Limpar com os três nulos e definir de novo.
    await setLocation(a.admin, a.branch1, null, null, null);
    await expect(register(worker, near)).rejects.toSatisfy(hasCode('FA550'));
    await setLocation(a.admin, a.branch1, LAT, LON, 100);
  });
});

describe('registrar presença', () => {
  it('dentro do raio grava a filial, a hora e a distância, sem a posição da pessoa', async () => {
    const result = await register(worker, near);
    expect(result).toMatchObject({ status: 'registered', branchName: a.branch1.name });
    expect(result.distanceM).toBeGreaterThan(50);
    expect(result.distanceM).toBeLessThan(62);
    const row = (await ownerPool.query('SELECT * FROM attendance WHERE id = $1', [result.id])).rows[0];
    expect(row).toMatchObject({ user_id: worker.id, branch_id: a.branch1.id, economic_group_id: a.group.id, accuracy_m: 12 });
    expect(Object.keys(row)).not.toContain('latitude');
    expect((await mine(worker))[0]).toMatchObject({ id: result.id, branchName: a.branch1.name });
  });

  it('tocar de novo em menos de um minuto, ou repetir o envio, não duplica', async () => {
    const first = await register(worker, near);
    expect((await register(worker, near)).id).toBe(first.id);
    const id = (await ownerPool.query('SELECT uuidv7() AS id')).rows[0].id;
    // Passado um minuto, é outra presença.
    await ownerPool.query('ALTER TABLE attendance DISABLE TRIGGER block_immutable_columns');
    await ownerPool.query("UPDATE attendance SET occurred_at = occurred_at - interval '2 minutes' WHERE user_id = $1", [worker.id]);
    await ownerPool.query('ALTER TABLE attendance ENABLE TRIGGER block_immutable_columns');
    const second = await register(worker, { ...near, id });
    expect(second.id).toBe(id);
    expect((await register(worker, { ...far, id })).id).toBe(id);
    // O id de outra pessoa não é reaproveitado.
    await expect(register(manager, { ...near, id })).rejects.toSatisfy(hasCode('FA005'));
  });

  it('fora do raio não grava e diz a distância; a filial de outra pessoa não conta', async () => {
    const before = (await ownerPool.query('SELECT count(*)::int AS n FROM attendance WHERE user_id = $1', [manager.id])).rows[0].n;
    const result = await register(manager, far);
    expect(result).toMatchObject({ status: 'outside', branchName: a.branch1.name, radiusM: 100 });
    expect(result.distanceM).toBeGreaterThan(540);
    expect(result.distanceM).toBeLessThan(570);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM attendance WHERE user_id = $1', [manager.id])).rows[0].n).toBe(before);
    // Quem só está habilitado na filial 2 (sem localização) não registra na filial 1, mesmo em cima dela.
    await expect(register(outsider, near)).rejects.toSatisfy(hasCode('FA550'));
    // Com as duas filiais localizadas, vale a mais próxima.
    await setLocation(a.admin, a.branch2, LAT + 0.005, LON, 80);
    expect(await register(outsider, far)).toMatchObject({ status: 'registered', branchName: a.branch2.name });
    expect(await register(outsider, near)).toMatchObject({ status: 'outside', branchName: a.branch2.name });
    expect(await register(a.admin, far)).toMatchObject({ status: 'registered', branchName: a.branch2.name });
  });

  it('precisão pior que o raio, localização simulada e dados inválidos são recusados', async () => {
    await expect(register(worker, { ...near, accuracy: 150 })).rejects.toSatisfy(hasCode('FA551'));
    await expect(register(worker, { ...near, mocked: true })).rejects.toSatisfy(hasCode('FA552'));
    for (const bad of [{ ...near, latitude: 'x' }, { ...near, latitude: 95 }, { ...near, longitude: null }, { ...near, accuracy: -1 },
      { latitude: LAT, longitude: LON }, { ...near, mocked: 'sim' }, { ...near, id: 'abc' }]) {
      await expect(register(worker, bad)).rejects.toSatisfy(hasCode('FA005'));
    }
  });

  it('a presença não é alterada nem apagada', async () => {
    const { id } = await register(manager, near);
    await expect(ownerPool.query('UPDATE attendance SET distance_m = 1 WHERE id = $1', [id])).rejects.toThrow();
    await expect(ownerPool.query('UPDATE attendance SET deleted_at = now() WHERE id = $1', [id])).rejects.toThrow();
    await expect(ownerPool.query('DELETE FROM attendance WHERE id = $1', [id])).rejects.toThrow();
    await expect(as(manager, 'INSERT INTO attendance (economic_group_id, branch_id, user_id, distance_m, accuracy_m) VALUES ($1, $2, $3, 0, 0)',
      [a.group.id, a.branch1.id, manager.id])).rejects.toMatchObject({ code: '42501' });
  });
});

describe('consulta do comparecimento', () => {
  it('quem tem attendance.view na filial vê quem registrou e quem não registrou no dia', async () => {
    // Todas as presenças a partir do meio-dia de hoje: perto da meia-noite, parte delas cairia no dia anterior.
    await ownerPool.query('ALTER TABLE attendance DISABLE TRIGGER block_immutable_columns');
    await ownerPool.query(
      `UPDATE attendance t SET occurred_at = x.noon + x.n * interval '2 minutes'
         FROM (SELECT id, row_number() OVER (ORDER BY occurred_at, id) AS n,
                      ((now() AT TIME ZONE 'America/Sao_Paulo')::date + time '12:00') AT TIME ZONE 'America/Sao_Paulo' AS noon
                 FROM attendance WHERE economic_group_id = $1) x
        WHERE t.id = x.id`, [a.group.id]);
    await ownerPool.query('ALTER TABLE attendance ENABLE TRIGGER block_immutable_columns');
    const result = await report(manager, a.branch1.id);
    expect(result.branchId).toBe(a.branch1.id);
    expect(result.branches).toEqual([{ id: a.branch1.id, name: a.branch1.name, hasLocation: true }]);
    const present = result.present.find((p) => p.userId === worker.id);
    expect(present).toMatchObject({ name: worker.name, count: 2 });
    expect(new Date(present.first).getTime()).toBeLessThan(new Date(present.last).getTime());
    expect(result.present.find((p) => p.userId === manager.id)).toMatchObject({ count: 1 });
    expect(result.absent.find((p) => p.userId === worker.id)).toBeUndefined();
    // Sem filial informada, usa a primeira visível; outro dia não tem ninguém presente.
    expect((await report(manager)).branchId).toBe(a.branch1.id);
    const yesterday = await report(manager, a.branch1.id, '2020-01-02');
    expect(yesterday.present).toEqual([]);
    expect(yesterday.absent.map((p) => p.userId)).toEqual(expect.arrayContaining([worker.id, manager.id]));
    expect(yesterday.absent.find((p) => p.userId === outsider.id)).toBeUndefined();
  });

  it('usuário desativado não entra como ausente', async () => {
    const gone = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name, is_active) VALUES ($1, $2, false) RETURNING *',
      [a.group.id, `Desligado ${tag()}`])).rows[0];
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [gone.id, a.branch1.id]);
    expect((await report(manager, a.branch1.id)).absent.find((p) => p.userId === gone.id)).toBeUndefined();
  });

  it('sem a permissão na filial não consulta; cada um vê só as próprias presenças', async () => {
    await expect(report(worker)).rejects.toSatisfy(hasCode('FA002'));
    await expect(report(manager, a.branch2.id)).rejects.toSatisfy(hasCode('FA002'));
    await expect(report(b.admin, a.branch1.id)).rejects.toSatisfy(hasCode('FA002'));
    const seen = await as(worker, 'SELECT DISTINCT user_id FROM v_attendance');
    expect(seen.map((r) => r.user_id)).toEqual([worker.id]);
    const all = await as(manager, 'SELECT DISTINCT user_id FROM v_attendance WHERE branch_id = $1', [a.branch1.id]);
    expect(all.map((r) => r.user_id)).toEqual(expect.arrayContaining([worker.id, manager.id]));
    expect(await as(b.admin, 'SELECT id FROM v_attendance')).toEqual([]);
    expect(await mine(outsider)).toHaveLength(1);
  });

  it('o Gerente dos grupos novos e dos que já existiam tem attendance.view', async () => {
    const { rows } = await ownerPool.query(
      `SELECT count(*)::int AS n FROM role r JOIN role_permission rp ON rp.role_id = r.id AND rp.deleted_at IS NULL
         JOIN permission p ON p.id = rp.permission_id WHERE r.economic_group_id = $1 AND r.name = 'GERENTE' AND p.code = 'attendance.view'`,
      [a.group.id],
    );
    expect(rows[0].n).toBe(1);
  });
});
