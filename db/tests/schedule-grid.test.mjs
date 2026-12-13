import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Escala, entrega 2: a grade (lançamentos por pessoa e dia, dias especiais, cópia de semana) e as conferências.

let a;
let manager;   // schedule.manage na filial 1
let ana;       // três pessoas do perfil "Balcão" na filial 1
let bia;
let caio;
let outsider;  // pessoa da filial 2
let counterRole;
let morning;   // turno 08:00 às 14:00 com almoço de 60 min às 11:00
let late;      // turno 14:00 às 20:00, sem intervalo

const tag = () => randomBytes(4).toString('hex');
const iso = (date) => date.toISOString().slice(0, 10);
const addDays = (text, days) => {
  const date = new Date(`${text}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() + days);
  return iso(date);
};
// A segunda-feira da semana que vem e o primeiro dia do mês que vem.
const today = new Date();
const MONDAY = addDays(iso(today), ((8 - today.getUTCDay()) % 7) + 7);
const NEXT_MONTH = iso(new Date(Date.UTC(today.getUTCFullYear(), today.getUTCMonth() + 1, 1)));

const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user.id]);
const setEntry = (client, user, date, data, branch = a.branch1) =>
  client.query('SELECT app.set_schedule_entry($1, $2, $3, $4::jsonb)', [branch.id, user.id, date, JSON.stringify(data)]);
const setDay = (client, date, data) => client.query('SELECT app.set_schedule_day($1, $2, $3::jsonb)', [a.branch1.id, date, JSON.stringify(data)]);
const grid = (client, from, days = 7) => client.query('SELECT app.schedule_grid($1, $2, $3) AS x', [a.branch1.id, from, days]).then((r) => r.rows[0].x);
const entryOf = (data, user, date) => data.entries.find((entry) => entry.user_id === user.id && entry.date === date);
const warningsOf = (data, type, date) => data.warnings.filter((warning) => warning.type === type && (date === undefined || warning.date === date));

async function userWith(name, branch, { role = null, codes = [] } = {}) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
  const roleId = role ?? (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0].id;
  if (codes.length > 0) await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [roleId, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, roleId, branch.id]);
  return user;
}

/** Regras e turnos da filial, dentro da transação do teste. */
async function prepare(client) {
  await asPerson(client, manager);
  const weekHours = [0, 1, 2, 3, 4, 5, 6].map((weekday) => ({ weekday, closed: false, open: '08:00', close: '22:00' }));
  await client.query('SELECT app.save_schedule_setting($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
    weekHours, floors: [{ roleId: counterRole, from: '08:00', to: '20:00', people: 2 }], overlapMinutes: 5, minSundaysOff: 1, hoursToleranceMinutes: 60,
  })]);
  const save = (data) => client.query('SELECT app.save_schedule_shift(NULL, $1, $2::jsonb) AS id', [a.branch1.id, JSON.stringify(data)]).then((r) => r.rows[0].id);
  morning = await save({ roleId: counterRole, name: 'Manhã', period: 'morning', startTime: '08:00', endTime: '14:00', breakMinutes: 60, breakStart: '11:00' });
  late = await save({ roleId: counterRole, name: 'Tarde', period: 'afternoon', startTime: '14:00', endTime: '20:00', breakMinutes: 0 });
}

beforeAll(async () => {
  ({ a } = await createFixtures());
  counterRole = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Balcão ${tag()}`])).rows[0].id;
  manager = await userWith('Gerente', a.branch1, { codes: ['schedule.manage'] });
  ana = await userWith('Ana', a.branch1, { role: counterRole });
  bia = await userWith('Bia', a.branch1, { role: counterRole });
  caio = await userWith('Caio', a.branch1, { role: counterRole });
  outsider = await userWith('Fora', a.branch2);
});

afterAll(closePools);

describe('lançamentos da grade', () => {
  it('o turno dá o horário e o intervalo, o gerente ajusta o almoço do dia, e folga, férias e limpar trocam o que havia', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      await client.query('SELECT app.set_schedule_person($1, $2, $3::jsonb)', [a.branch1.id, ana.id, JSON.stringify({ weeklyMinutes: 2640, preferredPeriod: 'afternoon' })]);
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning });
      let data = await grid(client, MONDAY);
      expect(data).toMatchObject({ from: MONDAY, to: addDays(MONDAY, 6) });
      expect(data.days).toHaveLength(7);
      expect(data.days[0]).toMatchObject({ date: MONDAY, weekday: 1, closed: false, open: '08:00', close: '22:00', special: false });
      expect(entryOf(data, ana, MONDAY)).toMatchObject({
        kind: 'work', shift_id: morning, role_id: counterRole, start_time: '08:00', end_time: '14:00',
        break_minutes: 60, break_start: '11:00', worked_minutes: 300, period: 'morning', off_preference: true,
      });

      // O almoço daquele dia muda só naquele dia; o turno continua igual.
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning, breakStart: '12:30' });
      expect(entryOf(await grid(client, MONDAY), ana, MONDAY)).toMatchObject({ break_start: '12:30', break_minutes: 60 });
      // Horário próprio, sem turno: o período sai da hora de início.
      await setEntry(client, ana, MONDAY, { kind: 'work', roleId: counterRole, startTime: '13:00', endTime: '19:00', breakMinutes: 15, breakStart: '16:00' });
      expect(entryOf(await grid(client, MONDAY), ana, MONDAY)).toMatchObject({ shift_id: null, worked_minutes: 345, period: 'afternoon', off_preference: false });

      await setEntry(client, ana, MONDAY, { kind: 'off' });
      expect(entryOf(await grid(client, MONDAY), ana, MONDAY)).toMatchObject({ kind: 'off', start_time: null, worked_minutes: 0, period: null });
      await setEntry(client, ana, MONDAY, { kind: 'vacation' });
      expect(entryOf(await grid(client, MONDAY), ana, MONDAY).kind).toBe('vacation');
      await setEntry(client, ana, MONDAY, { kind: 'clear' });
      expect(entryOf(await grid(client, MONDAY), ana, MONDAY)).toBeUndefined();
      // Limpar não apaga a linha: fica a exclusão lógica.
      expect((await client.query('SELECT count(*)::int AS n FROM schedule_entry WHERE user_id = $1 AND deleted_at IS NOT NULL', [ana.id])).rows[0].n).toBe(1);
    });
  });

  it('recusa lançamento inválido, pessoa de outra filial e quem não administra a escala', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      await expectCode(client, () => setEntry(client, ana, MONDAY, { kind: 'plantao' }), 'FA315');
      await expectCode(client, () => setEntry(client, ana, MONDAY, { kind: 'work' }), 'FA315');
      await expectCode(client, () => setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning, breakStart: '13:30' }), 'FA315');
      await expectCode(client, () => setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning, endTime: '07:00' }), 'FA315');
      await expectCode(client, () => setEntry(client, ana, MONDAY, { kind: 'work', shiftId: a.branch1.id }), 'FA315');
      await expectCode(client, () => setEntry(client, ana, addDays(MONDAY, 800), { kind: 'off' }), 'FA315');
      await expectCode(client, () => setEntry(client, outsider, MONDAY, { kind: 'off' }), 'FA006');
      await expectCode(client, () => grid(client, MONDAY, 60), 'FA317');
      await asPerson(client, ana);
      await expectCode(client, () => setEntry(client, ana, MONDAY, { kind: 'off' }), 'FA002');
      await expectCode(client, () => grid(client, MONDAY), 'FA002');
      await expectCode(client, () => setDay(client, MONDAY, { closed: true }), 'FA002');
    });
  });
});

describe('conferências da grade', () => {
  it('avisa almoço sem cobertura, sobre-escala curta, piso descoberto, fora do horário e horas da semana', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      await client.query('SELECT app.set_schedule_person($1, $2, $3::jsonb)', [a.branch1.id, ana.id, JSON.stringify({ weeklyMinutes: 2640 })]);
      await client.query('SELECT app.set_schedule_person($1, $2, $3::jsonb)', [a.branch1.id, caio.id, JSON.stringify({ weeklyMinutes: 2640 })]);
      const tuesday = addDays(MONDAY, 1);
      const wednesday = addDays(MONDAY, 2);
      // Segunda: Ana de manhã (almoço às 11:00), Bia o dia todo sem intervalo, Caio rende a Ana às 14:00 em ponto.
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning });
      await setEntry(client, bia, MONDAY, { kind: 'work', roleId: counterRole, startTime: '08:00', endTime: '20:00' });
      await setEntry(client, caio, MONDAY, { kind: 'work', shiftId: late });
      // Terça: só a Ana. Quarta: a Bia entra duas horas antes de a loja abrir. Caio de férias na quinta.
      await setEntry(client, ana, tuesday, { kind: 'work', shiftId: morning });
      await setEntry(client, bia, wednesday, { kind: 'work', roleId: counterRole, startTime: '06:00', endTime: '12:00' });
      await setEntry(client, caio, addDays(MONDAY, 3), { kind: 'vacation' });

      const data = await grid(client, MONDAY);
      expect(warningsOf(data, 'break', MONDAY)).toEqual([{ type: 'break', date: MONDAY, role_id: counterRole, from: '11:00', to: '12:00', have: 1, need: 2, by_goal: false }]);
      expect(warningsOf(data, 'coverage', MONDAY)).toEqual([]);
      expect(warningsOf(data, 'overlap', MONDAY)).toEqual([{ type: 'overlap', date: MONDAY, role_id: counterRole, user_id: ana.id, at: '14:00', have: 0, need: 5 }]);
      expect(warningsOf(data, 'coverage', tuesday)).toEqual([
        { type: 'coverage', date: tuesday, role_id: counterRole, from: '08:00', to: '11:00', have: 1, need: 2, by_goal: false },
        { type: 'coverage', date: tuesday, role_id: counterRole, from: '11:00', to: '12:00', have: 0, need: 2, by_goal: false },
        { type: 'coverage', date: tuesday, role_id: counterRole, from: '12:00', to: '14:00', have: 1, need: 2, by_goal: false },
        { type: 'coverage', date: tuesday, role_id: counterRole, from: '14:00', to: '20:00', have: 0, need: 2, by_goal: false },
      ]);
      expect(warningsOf(data, 'outside')).toEqual([{ type: 'outside', date: wednesday, user_id: bia.id, closed: false }]);
      // Dia sem ninguém escalado ainda não foi montado: não entra nos avisos de cobertura.
      expect(warningsOf(data, 'coverage', addDays(MONDAY, 4))).toEqual([]);
      // Horas: a Ana tem 10h de 44h; o Caio está de férias na semana e a Bia não tem carga, então não entram.
      expect(warningsOf(data, 'hours')).toEqual([{ type: 'hours', week: MONDAY, user_id: ana.id, minutes: 600, expected: 2640 }]);
      expect(data.hours.find((row) => row.user_id === caio.id && row.week === MONDAY)).toMatchObject({ minutes: 360, away: true });

      // Com o Caio chegando 5 minutos antes, o aviso de sobre-escala some.
      await setEntry(client, caio, MONDAY, { kind: 'work', shiftId: late, startTime: '13:55' });
      expect(warningsOf(await grid(client, MONDAY), 'overlap')).toEqual([]);
    });
  });

  it('dia especial fecha a loja ou troca o horário, e trabalhar em dia fechado vira aviso', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      const thursday = addDays(MONDAY, 3);
      await setDay(client, thursday, { closed: true, note: ' Feriado ' });
      await setEntry(client, ana, thursday, { kind: 'work', shiftId: morning });
      let data = await grid(client, MONDAY);
      expect(data.days[3]).toMatchObject({ date: thursday, closed: true, open: null, close: null, note: 'Feriado', special: true });
      expect(warningsOf(data, 'outside')).toEqual([{ type: 'outside', date: thursday, user_id: ana.id, closed: true }]);
      expect(warningsOf(data, 'coverage', thursday)).toEqual([]);

      await setDay(client, thursday, { open: '09:00', close: '13:00' });
      data = await grid(client, MONDAY);
      expect(data.days[3]).toMatchObject({ closed: false, open: '09:00', close: '13:00', note: null, special: true });
      // O piso só é cobrado dentro do horário daquele dia.
      expect(warningsOf(data, 'coverage', thursday).map((warning) => [warning.from, warning.to])).toEqual([['09:00', '11:00'], ['11:00', '12:00'], ['12:00', '13:00']]);

      await expectCode(client, () => setDay(client, thursday, { open: '13:00', close: '09:00' }), 'FA316');
      await expectCode(client, () => setDay(client, thursday, { closed: false }), 'FA316');
      await expectCode(client, () => setDay(client, thursday, { closed: true, note: 'x'.repeat(61) }), 'FA316');
      await setDay(client, thursday, { clear: true });
      expect((await grid(client, MONDAY)).days[3]).toMatchObject({ closed: false, open: '08:00', close: '22:00', special: false });
    });
  });

  it('avisa quem trabalha todos os domingos do mês, mesmo com a grade aberta em uma semana só', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      const first = new Date(`${NEXT_MONTH}T00:00:00Z`);
      const sundays = [];
      for (let day = new Date(first); day.getUTCMonth() === first.getUTCMonth(); day.setUTCDate(day.getUTCDate() + 1)) {
        if (day.getUTCDay() === 0) sundays.push(iso(day));
      }
      for (const sunday of sundays) await setEntry(client, ana, sunday, { kind: 'work', shiftId: morning });
      await setEntry(client, bia, sundays[0], { kind: 'work', shiftId: morning });

      // A semana do segundo domingo: a conta olha o mês inteiro.
      const weekStart = addDays(sundays[1], -6);
      let data = await grid(client, weekStart);
      expect(warningsOf(data, 'sunday')).toEqual([{ type: 'sunday', month: NEXT_MONTH, user_id: ana.id, have: 0, need: 1 }]);
      expect(data.sundays.find((row) => row.user_id === bia.id)).toMatchObject({ month: NEXT_MONTH, off: sundays.length - 1 });

      await setEntry(client, ana, sundays[2], { kind: 'off' });
      data = await grid(client, weekStart);
      expect(warningsOf(data, 'sunday')).toEqual([]);
      expect(data.sundays.find((row) => row.user_id === ana.id).off).toBe(1);
    });
  });
});

describe('necessidade pela meta de cupons', () => {
  it('sem histórico, a meta do mês é repartida por igual nas horas abertas e cobra o maior entre o piso e a demanda', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      const weekHours = [0, 1, 2, 3, 4, 5, 6].map((weekday) => ({ weekday, closed: false, open: '08:00', close: '22:00' }));
      const save = (capacity) => client.query('SELECT app.save_schedule_setting($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
        weekHours, floors: [{ roleId: counterRole, from: '08:00', to: '20:00', people: 2 }], couponCapacity: capacity,
      })]);
      await save([{ roleId: counterRole, perHour: 10 }]);
      // 25 cupons por hora em todas as horas abertas do mês: 3 pessoas com 10 cupons por hora cada.
      const first = new Date(`${NEXT_MONTH}T00:00:00Z`);
      const daysInMonth = new Date(Date.UTC(first.getUTCFullYear(), first.getUTCMonth() + 1, 0)).getUTCDate();
      // A meta é de quem tem goals.manage; a escala só a lê.
      await asPerson(client, a.admin);
      await client.query("SELECT app.set_sales_target($1, $2::date, NULL, 'coupons', NULL, NULL, NULL, $3)", [a.branch1.id, NEXT_MONTH, 25 * 14 * daysInMonth]);
      await asPerson(client, manager);
      const day = addDays(NEXT_MONTH, 9);
      for (const person of [ana, bia]) await setEntry(client, person, day, { kind: 'work', roleId: counterRole, startTime: '08:00', endTime: '22:00' });

      const data = await grid(client, day, 1);
      expect(data.has_history).toBe(false);
      expect(data.coupon_goals).toEqual([{ month: NEXT_MONTH, amount: 25 * 14 * daysInMonth }]);
      expect(data.demand).toHaveLength(14);
      expect(data.demand[0]).toEqual({ date: day, hour: 8, coupons: 25, roles: [{ role_id: counterRole, people: 3 }] });
      // O piso de 2 está coberto; a meta pede 3 o dia todo, inclusive depois das 20:00, onde não há piso.
      expect(warningsOf(data, 'coverage', day)).toEqual([{ type: 'coverage', date: day, role_id: counterRole, from: '08:00', to: '22:00', have: 2, need: 3, by_goal: true }]);

      // Com a terceira pessoa, a demanda fica atendida.
      await setEntry(client, caio, day, { kind: 'work', roleId: counterRole, startTime: '08:00', endTime: '22:00' });
      expect(warningsOf(await grid(client, day, 1), 'coverage', day)).toEqual([]);
      // Sem capacidade no perfil, vale só o piso e a grade não devolve demanda.
      await setEntry(client, caio, day, { kind: 'clear' });
      await save([]);
      const plain = await grid(client, day, 1);
      expect(plain.demand).toEqual([]);
      expect(warningsOf(plain, 'coverage', day)).toEqual([]);

      await expectCode(client, () => save([{ roleId: counterRole, perHour: 0 }]), 'FA312');
      await expectCode(client, () => save([{ roleId: counterRole, perHour: 10 }, { roleId: counterRole, perHour: 20 }]), 'FA312');
      await expectCode(client, () => save([{ roleId: a.branch1.id, perHour: 10 }]), 'FA312');
    });
  });
});

describe('cópia de semana', () => {
  it('leva trabalho e folga para as semanas seguintes e preserva férias e atestado do destino', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      const copy = (source, target, weeks) =>
        client.query('SELECT app.copy_schedule_week($1, $2, $3, $4) AS n', [a.branch1.id, source, target, weeks]).then((r) => r.rows[0].n);
      const next = addDays(MONDAY, 7);
      const third = addDays(MONDAY, 14);
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning, breakStart: '12:00' });
      await setEntry(client, ana, addDays(MONDAY, 6), { kind: 'off' });
      await setEntry(client, bia, MONDAY, { kind: 'work', shiftId: late });
      await setEntry(client, bia, addDays(MONDAY, 1), { kind: 'sick' });
      // No destino: a Bia de férias na segunda e o Caio com um trabalho que a cópia substitui.
      await setEntry(client, bia, next, { kind: 'vacation' });
      await setEntry(client, caio, next, { kind: 'work', shiftId: late });

      expect(await copy(MONDAY, next, 2)).toBe(5);
      const second = await grid(client, next);
      expect(entryOf(second, ana, next)).toMatchObject({ kind: 'work', shift_id: morning, break_start: '12:00' });
      expect(entryOf(second, ana, addDays(next, 6)).kind).toBe('off');
      expect(entryOf(second, bia, next).kind).toBe('vacation');
      expect(entryOf(second, bia, addDays(next, 1))).toBeUndefined();
      expect(entryOf(second, caio, next)).toBeUndefined();
      expect(entryOf(await grid(client, third), bia, third)).toMatchObject({ kind: 'work', shift_id: late });

      await expectCode(client, () => copy(MONDAY, addDays(next, 1), 1), 'FA317');
      await expectCode(client, () => copy(next, MONDAY, 1), 'FA317');
      await expectCode(client, () => copy(MONDAY, next, 9), 'FA317');
      await asPerson(client, ana);
      await expectCode(client, () => copy(MONDAY, next, 1), 'FA002');
    });
  });
});

describe('quem vê a grade', () => {
  it('só quem administra a escala da filial lê os lançamentos', async () => {
    const day = addDays(MONDAY, 2);
    await ownerPool.query("INSERT INTO schedule_entry (economic_group_id, branch_id, user_id, work_date, kind) VALUES ($1, $2, $3, $4, 'off')", [a.group.id, a.branch1.id, ana.id, day]);
    const count = (user) => asUser(user.id, (client) => client.query('SELECT count(*)::int AS n FROM v_schedule_entry WHERE user_id = $1', [ana.id]).then((r) => r.rows[0].n));
    expect(await count(manager)).toBe(1);
    expect(await count(ana)).toBe(0);
    expect(await count(outsider)).toBe(0);
  });
});
