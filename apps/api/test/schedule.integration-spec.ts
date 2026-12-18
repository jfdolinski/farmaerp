// Cadastros da escala contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const PASSWORD = 'farmaerp-dev-123';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

const codeOf = (response: { body: unknown }) => (response.body as Json).code as string;

describe('cadastros da escala contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'put', path: string, email = MANAGER) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const config = async (email = MANAGER) => (await call('get', `/admin/schedule/config?branch=${CENTRO}`, email).expect(200)).body as Json;

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [MANAGER, OPERATOR]) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp()).send({ email, password: PASSWORD }).expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  it('o gerente grava as regras da filial e a tela recebe de volta', async () => {
    const before = await config();
    expect(before.branch.id).toBe(CENTRO);
    expect(before.setting.week_hours).toHaveLength(7);
    const role = (before.roles as Json[])[0];
    const weekHours = [0, 1, 2, 3, 4, 5, 6].map((weekday) => ({ weekday, closed: false, open: '08:00', close: weekday === 0 ? '20:00' : '22:00' }));
    const body = { weekHours, floors: [{ roleId: role.id, from: '08:00', to: '20:00', people: 2 }], couponCapacity: [{ roleId: role.id, perHour: 12 }], overlapMinutes: 5, minSundaysOff: 1, hoursToleranceMinutes: 60 };
    await call('put', `/admin/schedule/setting?branch=${CENTRO}`).send(body).expect(200);
    const after = await config();
    expect(after.configured).toBe(true);
    expect(after.setting.week_hours[0]).toEqual({ weekday: 0, closed: false, open: '08:00', close: '20:00' });
    expect(after.setting.floors).toEqual([{ roleId: role.id, from: '08:00', to: '20:00', people: 2 }]);
    expect(after.setting.coupon_capacity).toEqual([{ roleId: role.id, perHour: 12 }]);
    expect(codeOf(await call('put', `/admin/schedule/setting?branch=${CENTRO}`).send({ ...body, couponCapacity: [{ roleId: role.id, perHour: 0 }] }).expect(422))).toBe('FA312');

    expect(codeOf(await call('put', `/admin/schedule/setting?branch=${CENTRO}`).send({ ...body, overlapMinutes: 99 }).expect(422))).toBe('FA312');
    expect(codeOf(await call('put', `/admin/schedule/setting?branch=${CENTRO}`).send({ ...body, pad: 'x'.repeat(60_000) }).expect(422))).toBe('FA312');
    expect(codeOf(await call('put', '/admin/schedule/setting?branch=loja').send(body).expect(422))).toBe('FA005');
    expect(codeOf(await call('put', `/admin/schedule/setting?branch=${CENTRO}`, OPERATOR).send(body).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', `/admin/schedule/config?branch=${CENTRO}`, OPERATOR).expect(403))).toBe('FA002');
    // Sem filial, a tela abre na primeira que a pessoa administra.
    const first = (await call('get', '/admin/schedule/config', MANAGER).expect(200)).body as Json;
    expect((first.branches as Json[]).map((item) => item.id)).toContain((first.branch as Json).id);
  });

  it('cria e altera um turno e guarda a carga e o turno preferido de uma pessoa', async () => {
    const data = await config();
    const role = (data.roles as Json[])[0];
    const name = `Manhã ${randomBytes(3).toString('hex')}`;
    const shift = { roleId: role.id, name, period: 'morning', startTime: '07:55', endTime: '14:00', breakMinutes: 15, breakStart: '10:30' };
    const { id } = (await call('post', `/admin/schedule/shifts?branch=${CENTRO}`).send(shift).expect(201)).body as Json;
    expect(((await config()).shifts as Json[]).find((item) => item.id === id)).toMatchObject({ name: name.toUpperCase(), start_time: '07:55', break_start: '10:30', is_active: true });
    await call('post', `/admin/schedule/shifts/${id}?branch=${CENTRO}`).send({ ...shift, isActive: false }).expect(200);
    expect(((await config()).shifts as Json[]).find((item) => item.id === id)).toMatchObject({ is_active: false });
    expect(codeOf(await call('post', `/admin/schedule/shifts?branch=${CENTRO}`).send({ ...shift, endTime: '07:00' }).expect(422))).toBe('FA313');
    expect(codeOf(await call('post', `/admin/schedule/shifts?branch=${CENTRO}`, OPERATOR).send(shift).expect(403))).toBe('FA002');

    const person = (data.people as Json[])[0];
    await call('put', `/admin/schedule/people/${person.user_id}?branch=${CENTRO}`).send({ weeklyMinutes: 2640, preferredPeriod: 'afternoon' }).expect(200);
    expect(((await config()).people as Json[]).find((item) => item.user_id === person.user_id)).toMatchObject({ weekly_minutes: 2640, preferred_period: 'afternoon' });
    expect(codeOf(await call('put', `/admin/schedule/people/${person.user_id}?branch=${CENTRO}`).send({ weeklyMinutes: 5 }).expect(422))).toBe('FA314');
    await call('put', `/admin/schedule/people/${person.user_id}?branch=${CENTRO}`).send({ weeklyMinutes: person.weekly_minutes, preferredPeriod: person.preferred_period }).expect(200);
  });

  it('lança, lê e copia a grade, com os avisos e os dias especiais', async () => {
    // Uma segunda-feira bem à frente, para não esbarrar em escala de verdade do banco de desenvolvimento.
    const start = new Date();
    start.setUTCDate(start.getUTCDate() + 280 + ((8 - start.getUTCDay()) % 7));
    const day = (offset: number) => {
      const date = new Date(start);
      date.setUTCDate(date.getUTCDate() + offset);
      return date.toISOString().slice(0, 10);
    };
    const data = await config();
    const person = (data.people as Json[])[0];
    const role = (data.roles as Json[])[0];
    const grid = async (from: string, days = 7) => (await call('get', `/admin/schedule/grid?branch=${CENTRO}&from=${from}&days=${days}`).expect(200)).body as Json;
    const entry = (date: string) => `/admin/schedule/entries/${person.user_id}/${date}?branch=${CENTRO}`;
    const work = { kind: 'work', roleId: role.id, startTime: '09:00', endTime: '15:00', breakMinutes: 60, breakStart: '12:00' };

    await call('put', entry(day(0))).send(work).expect(200);
    await call('put', entry(day(1))).send({ kind: 'off' }).expect(200);
    await call('put', `/admin/schedule/days/${day(2)}?branch=${CENTRO}`).send({ closed: true, note: 'Feriado' }).expect(200);
    const week = await grid(day(0));
    expect(week.days).toHaveLength(7);
    expect(week.days[2]).toMatchObject({ date: day(2), closed: true, note: 'FERIADO', special: true });
    expect((week.entries as Json[]).filter((item) => item.user_id === person.user_id)).toMatchObject([
      { date: day(0), kind: 'work', start_time: '09:00', break_start: '12:00', worked_minutes: 300 },
      { date: day(1), kind: 'off' },
    ]);
    expect(Array.isArray(week.warnings)).toBe(true);
    // Com capacidade no perfil, a grade devolve a demanda de cupons por hora (ou vazia, sem meta e sem vendas recentes).
    expect(Array.isArray(week.demand)).toBe(true);
    expect(Array.isArray(week.coupon_goals)).toBe(true);
    expect(typeof week.has_history).toBe('boolean');
    expect((await grid(day(0), 35)).days).toHaveLength(35);

    const copied = (await call('post', `/admin/schedule/copy-week?branch=${CENTRO}`).send({ source: day(0), target: day(7), weeks: 1 }).expect(200)).body as Json;
    expect(copied.copied).toBeGreaterThanOrEqual(2);
    expect(((await grid(day(7))).entries as Json[]).find((item) => item.user_id === person.user_id && item.date === day(7))).toMatchObject({ kind: 'work', end_time: '15:00' });

    expect(codeOf(await call('put', entry(day(0))).send({ ...work, endTime: '08:00' }).expect(422))).toBe('FA315');
    expect(codeOf(await call('put', entry('2027-02-31')).send(work).expect(422))).toBe('FA315');
    expect(codeOf(await call('put', `/admin/schedule/days/${day(2)}?branch=${CENTRO}`).send({ open: '10:00' }).expect(422))).toBe('FA316');
    expect(codeOf(await call('get', `/admin/schedule/grid?branch=${CENTRO}&from=amanha`).expect(422))).toBe('FA317');
    expect(codeOf(await call('post', `/admin/schedule/copy-week?branch=${CENTRO}`).send({ source: day(1), target: day(7) }).expect(422))).toBe('FA317');
    expect(codeOf(await call('get', `/admin/schedule/grid?branch=${CENTRO}&from=${day(0)}`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', entry(day(0)), OPERATOR).send(work).expect(403))).toBe('FA002');

    // Publicar leva a grade para a pessoa; antes disso ela não vê nada.
    const mine = async (email: string) => ((await call('get', `/schedule/mine?from=${day(0)}&days=7`, email).expect(200)).body as Json).days as Json[];
    const owner = [MANAGER, OPERATOR].find((email) => email.startsWith(String(person.name).split(' ')[0].toLowerCase())) ?? MANAGER;
    const published = (await call('post', `/admin/schedule/publish?branch=${CENTRO}`).send({ from: day(0), to: day(6) }).expect(200)).body as Json;
    expect(published.days).toBeGreaterThanOrEqual(2);
    expect((await grid(day(0))).publication).toMatchObject({ pending: 0 });
    expect((await mine(owner)).filter((item) => item.date === day(0))).toMatchObject([{ kind: 'work', start_time: '09:00', end_time: '15:00' }]);
    expect(codeOf(await call('post', `/admin/schedule/publish?branch=${CENTRO}`).send({ from: day(6), to: day(0) }).expect(422))).toBe('FA318');
    expect(codeOf(await call('post', `/admin/schedule/publish?branch=${CENTRO}`, OPERATOR).send({ from: day(0), to: day(6) }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/schedule/mine?from=ontem').expect(422))).toBe('FA317');

    // Deixa as duas semanas como estavam.
    for (const offset of [0, 1, 7, 8]) await call('put', entry(day(offset))).send({ kind: 'clear' }).expect(200);
    await call('put', `/admin/schedule/days/${day(2)}?branch=${CENTRO}`).send({ clear: true }).expect(200);
    await call('post', `/admin/schedule/publish?branch=${CENTRO}`).send({ from: day(0), to: day(13) }).expect(200);
    expect(await mine(owner)).toEqual([]);
  });
});
