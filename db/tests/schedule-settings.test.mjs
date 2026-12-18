import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Escala, entrega 1: regras da filial, turnos por perfil e os dados da pessoa (carga e turno preferido).

let a;
let b;
let manager;   // schedule.manage na filial 1
let clerk;     // perfil "Balcão" na filial 1, sem a permissão
let counterRole;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
const week = (changes = {}) =>
  [0, 1, 2, 3, 4, 5, 6].map((weekday) => ({ weekday, closed: false, open: '08:00', close: weekday === 0 ? '20:00' : '22:00', ...(changes[weekday] ?? {}) }));
const setting = (changes = {}) => ({ weekHours: week(), floors: [{ roleId: counterRole, from: '08:00', to: '20:00', people: 2 }], overlapMinutes: 5, minSundaysOff: 1, ...changes });
const saveSetting = (client, branch, data) => client.query('SELECT app.save_schedule_setting($1, $2::jsonb)', [branch.id, JSON.stringify(data)]);
const shift = (changes = {}) => ({ roleId: counterRole, name: 'Manhã', period: 'morning', startTime: '07:55', endTime: '14:00', breakMinutes: 15, breakStart: '10:30', ...changes });
const saveShift = (client, id, branch, data) =>
  client.query('SELECT app.save_schedule_shift($1, $2, $3::jsonb) AS id', [id, branch.id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const config = (client, branch) => client.query('SELECT app.schedule_config($1) AS x', [branch.id]).then((r) => r.rows[0].x);
const setPerson = (client, branch, user, data) => client.query('SELECT app.set_schedule_person($1, $2, $3::jsonb)', [branch.id, user.id, JSON.stringify(data)]);

async function userWith(name, branch, { role = null, codes = [] } = {}) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
  const roleId = role ?? (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0].id;
  if (codes.length > 0) await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [roleId, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, roleId, branch.id]);
  return user;
}

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  counterRole = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Balcão ${tag()}`])).rows[0].id;
  manager = await userWith('GERENTE', a.branch1, { codes: ['schedule.manage'] });
  clerk = await userWith('BALCONISTA', a.branch1, { role: counterRole });
});

afterAll(closePools);

describe('regras da escala', () => {
  it('a filial sem regras gravadas mostra o padrão; gravar guarda horário, piso, sobre-escala e domingos', async () => {
    await asOwner(async (client) => {
      await asPerson(client, manager);
      const before = await config(client, a.branch1);
      expect(before).toMatchObject({ configured: false, setting: { overlap_minutes: 5, min_sundays_off: 1, hours_tolerance_minutes: 60, floors: [] } });
      expect(before.setting.week_hours).toHaveLength(7);
      expect(before.branches.map((branch) => branch.id)).toEqual([a.branch1.id]);
      // Sem filial informada, abre a primeira em que a pessoa monta a escala.
      expect((await client.query('SELECT app.schedule_config(NULL) AS x')).rows[0].x.branch.id).toBe(a.branch1.id);

      await saveSetting(client, a.branch1, setting({ weekHours: week({ 0: { closed: true } }), overlapMinutes: 10, minSundaysOff: 2 }));
      const after = await config(client, a.branch1);
      expect(after).toMatchObject({ configured: true, setting: { overlap_minutes: 10, min_sundays_off: 2 } });
      expect(after.setting.week_hours[0]).toEqual({ weekday: 0, closed: true, open: null, close: null });
      expect(after.setting.week_hours[6]).toEqual({ weekday: 6, closed: false, open: '08:00', close: '22:00' });
      expect(after.setting.floors).toEqual([{ roleId: counterRole, from: '08:00', to: '20:00', people: 2 }]);
      // Gravar de novo altera a mesma linha.
      await saveSetting(client, a.branch1, setting());
      expect((await client.query('SELECT count(*)::int AS n FROM schedule_setting WHERE branch_id = $1', [a.branch1.id])).rows[0].n).toBe(1);
      expect((await config(client, a.branch1)).setting.overlap_minutes).toBe(5);
    });
  });

  it('recusa regras estragadas e quem não monta a escala da filial', async () => {
    await asOwner(async (client) => {
      await asPerson(client, manager);
      const bad = [
        setting({ weekHours: week().slice(1) }),
        setting({ weekHours: week({ 3: { weekday: 2 } }) }),
        setting({ weekHours: week({ 1: { close: '07:00' } }) }),
        setting({ weekHours: week({ 1: { open: '8h' } }) }),
        setting({ weekHours: week().map((day) => ({ ...day, closed: true })) }),
        setting({ floors: [{ roleId: counterRole, from: '10:00', to: '09:00', people: 1 }] }),
        setting({ floors: [{ roleId: counterRole, from: '08:00', to: '20:00', people: 0 }] }),
        setting({ floors: [{ roleId: b.branch1.id, from: '08:00', to: '20:00', people: 1 }] }),
        setting({ overlapMinutes: 61 }),
        setting({ minSundaysOff: 6 }),
        { floors: [] },
      ];
      for (const data of bad) await expectCode(client, () => saveSetting(client, a.branch1, data), 'FA312');
      await expectCode(client, () => saveSetting(client, a.branch2, setting()), 'FA002');
      await expectCode(client, () => saveSetting(client, b.branch1, setting()), 'FA006');
      await asPerson(client, clerk);
      await expectCode(client, () => saveSetting(client, a.branch1, setting()), 'FA002');
      await expectCode(client, () => config(client, a.branch1), 'FA002');
      await expectCode(client, () => client.query('SELECT app.schedule_config(NULL)'), 'FA006');
    });
  });
});

describe('turnos', () => {
  it('cria, altera e desativa o turno do perfil; o intervalo precisa caber no turno', async () => {
    await asOwner(async (client) => {
      await asPerson(client, manager);
      const id = await saveShift(client, null, a.branch1, shift());
      let row = (await config(client, a.branch1)).shifts.find((item) => item.id === id);
      expect(row).toMatchObject({ role_id: counterRole, name: 'MANHÃ', period: 'morning', start_time: '07:55', end_time: '14:00', break_minutes: 15, break_start: '10:30', is_active: true });

      // O perfil não muda depois de criado; sem intervalo, o horário dele some.
      await saveShift(client, id, a.branch1, shift({ roleId: null, name: 'MANHÃ CURTA', endTime: '12:00', breakMinutes: 0, isActive: false }));
      row = (await config(client, a.branch1)).shifts.find((item) => item.id === id);
      expect(row).toMatchObject({ role_id: counterRole, name: 'MANHÃ CURTA', end_time: '12:00', break_minutes: 0, break_start: null, is_active: false });

      const bad = [
        shift({ name: ' ' }), shift({ name: 'x'.repeat(41) }), shift({ period: 'madrugada' }), shift({ endTime: '07:00' }), shift({ startTime: '25:00' }),
        shift({ breakMinutes: 181 }), shift({ breakStart: null }), shift({ breakStart: '07:00' }), shift({ breakStart: '13:50' }),
        shift({ roleId: b.branch1.id }), shift({ roleId: null }),
      ];
      for (const data of bad) await expectCode(client, () => saveShift(client, null, a.branch1, data), 'FA313');
      await expectCode(client, () => saveShift(client, id, a.branch2, shift()), 'FA002');
      await expectCode(client, () => saveShift(client, a.branch1.id, a.branch1, shift()), 'FA006');
      await asPerson(client, clerk);
      await expectCode(client, () => saveShift(client, null, a.branch1, shift()), 'FA002');
    });
  });
});

describe('dados da pessoa', () => {
  it('guarda a carga semanal e o turno preferido de quem trabalha na filial e conta as pessoas por perfil', async () => {
    await asOwner(async (client) => {
      await asPerson(client, manager);
      await setPerson(client, a.branch1, clerk, { weeklyMinutes: 2640, preferredPeriod: 'morning' });
      let data = await config(client, a.branch1);
      expect(data.people.find((person) => person.user_id === clerk.id)).toMatchObject({ name: clerk.name, role_ids: [counterRole], weekly_minutes: 2640, preferred_period: 'morning' });
      expect(data.roles.find((role) => role.id === counterRole).people).toBe(1);

      // Vazio volta a "não informado", na mesma linha.
      await setPerson(client, a.branch1, clerk, { weeklyMinutes: '', preferredPeriod: null });
      data = await config(client, a.branch1);
      expect(data.people.find((person) => person.user_id === clerk.id)).toMatchObject({ weekly_minutes: null, preferred_period: null });
      expect((await client.query('SELECT count(*)::int AS n FROM schedule_person WHERE user_id = $1', [clerk.id])).rows[0].n).toBe(1);

      for (const bad of [{ weeklyMinutes: 30 }, { weeklyMinutes: 3601 }, { weeklyMinutes: 'muitas' }, { preferredPeriod: 'madrugada' }]) {
        await expectCode(client, () => setPerson(client, a.branch1, clerk, bad), 'FA314');
      }
      // Pessoa de outra filial ou de outra rede não é da equipe desta filial.
      await expectCode(client, () => setPerson(client, a.branch1, b.admin, { weeklyMinutes: 2400 }), 'FA006');
      await asPerson(client, clerk);
      await expectCode(client, () => setPerson(client, a.branch1, clerk, { weeklyMinutes: 2400 }), 'FA002');
    });
  });
});

describe('quem vê', () => {
  it('quem trabalha na filial vê os turnos dela e os próprios dados; outra rede não vê nada', async () => {
    const shiftId = (await ownerPool.query(
      "INSERT INTO schedule_shift (economic_group_id, branch_id, role_id, name, period, start_time, end_time) VALUES ($1, $2, $3, 'Tarde', 'afternoon', '13:55', '20:00') RETURNING id",
      [a.group.id, a.branch1.id, counterRole])).rows[0].id;
    await ownerPool.query('INSERT INTO schedule_person (economic_group_id, user_id, weekly_minutes) VALUES ($1, $2, 2400), ($1, $3, 2640)', [a.group.id, clerk.id, manager.id]);
    const seen = (user) => asUser(user.id, async (client) => ({
      shifts: (await client.query('SELECT count(*)::int AS n FROM v_schedule_shift WHERE id = $1', [shiftId])).rows[0].n,
      people: (await client.query('SELECT user_id FROM v_schedule_person WHERE user_id = ANY ($1)', [[clerk.id, manager.id]])).rows.map((row) => row.user_id).sort(),
    }));
    expect(await seen(clerk)).toEqual({ shifts: 1, people: [clerk.id] });
    expect(await seen(manager)).toEqual({ shifts: 1, people: [clerk.id, manager.id].sort() });
    expect(await seen(b.admin)).toEqual({ shifts: 0, people: [] });
  });
});
