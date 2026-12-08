import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Tarefas: a rotina (frequência de minutos a anos), a geração por filial, a execução por quem tem
// o perfil (iniciar, preencher, anexar, finalizar), o atraso e o cancelamento pelo gerente.

let a;
let b;
let clerk;      // perfil "Balcão" na filial 1
let colleague;  // o mesmo perfil na filial 1
let other;      // o mesmo perfil só na filial 2
let reviewer;   // acompanha a filial 1, sem o perfil
let counterRole;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asWorker = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'tasks', true)");
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [user.id]);
const ITEM_CHECK = '019a0000-0000-7000-8000-0000000000a1';
const ITEM_TEXT = '019a0000-0000-7000-8000-0000000000a2';
const ITEM_NUMBER = '019a0000-0000-7000-8000-0000000000a3';
const routine = (changes = {}) => ({
  title: 'Conferir a geladeira', description: 'Anote a temperatura.', roles: [counterRole], branches: [a.branch1.id, a.branch2.id],
  frequencyUnit: 'day', frequencyInterval: 1, startTime: '08:00', endTime: null, weekdays: [], startsOn: '2026-01-05', endsOn: null,
  startTolerance: 30, duration: 20, points: 10, noteRequired: false, photoRequired: false, videoRequired: false, audioRequired: false,
  items: [
    { id: ITEM_CHECK, label: 'Porta fechada', kind: 'check', required: true },
    { id: ITEM_TEXT, label: 'Quem conferiu', kind: 'text', required: false },
    { id: ITEM_NUMBER, label: 'Temperatura', kind: 'number', required: true },
  ],
  ...changes,
});
const save = (client, changes, id = null) =>
  client.query('SELECT app.save_task_routine($1, $2::jsonb) AS id', [id, JSON.stringify(routine(changes))]).then((r) => r.rows[0].id);
/** A próxima ocorrência depois de um instante de Brasília, como texto de Brasília. */
const next = (client, id, after) =>
  client.query(
    `SELECT to_char(app.task_next_run(t, $2::timestamp AT TIME ZONE 'America/Sao_Paulo') AT TIME ZONE 'America/Sao_Paulo', 'YYYY-MM-DD HH24:MI') AS n
       FROM task_routine t WHERE t.id = $1`, [id, after]).then((r) => r.rows[0].n);
/** Põe a rotina para gerar agora, roda a rotina da API e volta para a pessoa. */
async function generate(client, id, person, at = "now() - interval '1 minute'") {
  await client.query(`UPDATE task_routine SET next_run_at = ${at} WHERE id = $1`, [id]);
  await asWorker(client);
  const count = (await client.query('SELECT app.generate_tasks() AS n')).rows[0].n;
  await asPerson(client, person);
  return count;
}
const mine = (client) => client.query('SELECT app.my_tasks() AS x').then((r) => r.rows[0].x);
const call = (client, fn, id, data) =>
  client.query(`SELECT app.${fn}($1, $2::jsonb) AS x`, [id, JSON.stringify(data)]).then((r) => r.rows[0].x);
const addFile = (client, taskId, kind = 'photo', type = 'image/jpeg', size = 1000) =>
  client.query('SELECT app.add_task_file($1, $2, $3, $4, $5) AS x', [taskId, kind, type, size, 'a'.repeat(64)]).then((r) => r.rows[0].x.id);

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
  clerk = await userWith('Balconista', a.branch1, { role: counterRole });
  colleague = await userWith('Colega', a.branch1, { role: counterRole });
  other = await userWith('Outra loja', a.branch2, { role: counterRole });
  reviewer = await userWith('Gerente', a.branch1, { codes: ['tasks.review', 'tasks.configure'] });
});
afterAll(closePools);

describe('rotina', () => {
  it('cria, lista e altera; pede permissão em todas as filiais da rotina', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client, { items: [{ label: ' Chão limpo ', kind: 'check' }] });
      let list = (await client.query('SELECT app.task_routines() AS x')).rows[0].x;
      let row = list.routines.find((r) => r.id === id);
      expect(row).toMatchObject({ title: 'Conferir a geladeira', frequency_unit: 'day', frequency_interval: 1, start_time: '08:00', end_time: null,
        start_tolerance_minutes: 30, duration_minutes: 20, points: 10, is_active: true, can_edit: true, weekdays: [] });
      expect(row.items).toMatchObject([{ label: 'Chão limpo', kind: 'check', required: false }]);
      expect(row.items[0].id).toMatch(/^[0-9a-f-]{36}$/);
      expect(row.branch_names).toEqual([a.branch1.name, a.branch2.name].sort());
      expect(row.next_run_at).not.toBeNull();
      expect(list.roles.some((r) => r.id === counterRole)).toBe(true);
      await save(client, { title: 'Conferir o freezer', isActive: false, weekdays: [1, 3, 1], items: row.items }, id);
      list = (await client.query('SELECT app.task_routines() AS x')).rows[0].x;
      row = list.routines.find((r) => r.id === id);
      expect(row).toMatchObject({ title: 'Conferir o freezer', is_active: false, weekdays: [1, 3] });

      // Quem cadastra só na filial 1 vê a rotina das duas, mas não altera nem cria nas duas.
      await asPerson(client, reviewer);
      list = (await client.query('SELECT app.task_routines() AS x')).rows[0].x;
      expect(list.routines.find((r) => r.id === id)).toMatchObject({ can_edit: false });
      expect(list.branches.map((x) => x.id)).toEqual([a.branch1.id]);
      await expectCode(client, () => save(client, {}, id), 'FA002');
      await expectCode(client, () => save(client), 'FA002');
      expect(await save(client, { branches: [a.branch1.id] })).toMatch(/^[0-9a-f-]{36}$/);
      await asPerson(client, clerk);
      await expectCode(client, () => client.query('SELECT app.task_routines()'), 'FA002');
      await expectCode(client, () => save(client, { branches: [a.branch1.id] }), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => save(client, {}, id), 'FA006');
    });
  });

  it('recusa dados inválidos', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      for (const changes of [
        { title: ' ' }, { title: 'x'.repeat(121) }, { roles: [] }, { roles: [a.branch1.id] }, { roles: 'todos' }, { frequencyUnit: 'século' },
        { frequencyInterval: 0 }, { frequencyInterval: 1001 }, { startTime: '25:00' }, { startTime: null }, { endTime: '07:00' }, { weekdays: [7] },
        { startsOn: '05/01/2026' }, { endsOn: '2026-01-01' }, { startTolerance: 0 }, { duration: 0 }, { points: -1 },
        { items: [{ label: '', kind: 'check' }] }, { items: [{ label: 'Foto', kind: 'foto' }] }, { items: 'nenhum' },
        { items: [{ id: ITEM_CHECK, label: 'A', kind: 'check' }, { id: ITEM_CHECK, label: 'B', kind: 'check' }] },
        { items: Array.from({ length: 51 }, (_, n) => ({ label: `Item ${n}`, kind: 'check' })) },
      ]) {
        await expectCode(client, () => save(client, changes), 'FA277');
      }
      await expectCode(client, () => save(client, { branches: [b.branch1.id] }), 'FA002');
      await expectCode(client, () => save(client, { branches: [] }), 'FA002');
    });
  });

  it('próxima ocorrência: de minutos a anos, com janela do dia, dias da semana e vigência', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      // 05/01/2026 é segunda-feira.
      const minutes = await save(client, { frequencyUnit: 'minute', frequencyInterval: 15, startTime: '08:00', endTime: '09:00' });
      expect(await next(client, minutes, '2026-01-05 07:00')).toBe('2026-01-05 08:00');
      expect(await next(client, minutes, '2026-01-05 08:00')).toBe('2026-01-05 08:15');
      expect(await next(client, minutes, '2026-01-05 08:50')).toBe('2026-01-05 09:00');
      expect(await next(client, minutes, '2026-01-05 09:00')).toBe('2026-01-06 08:00');
      expect(await next(client, minutes, '2025-12-01 10:00')).toBe('2026-01-05 08:00');
      const hours = await save(client, { frequencyUnit: 'hour', frequencyInterval: 4, startTime: '06:00', weekdays: [1, 5] });
      expect(await next(client, hours, '2026-01-05 06:30')).toBe('2026-01-05 10:00');
      expect(await next(client, hours, '2026-01-05 22:00')).toBe('2026-01-09 06:00');
      const days = await save(client, { frequencyUnit: 'day', frequencyInterval: 3 });
      expect(await next(client, days, '2026-01-05 07:59')).toBe('2026-01-05 08:00');
      expect(await next(client, days, '2026-01-05 08:00')).toBe('2026-01-08 08:00');
      const weekdaysOnly = await save(client, { frequencyUnit: 'day', weekdays: [1, 2, 3, 4, 5] });
      expect(await next(client, weekdaysOnly, '2026-01-09 09:00')).toBe('2026-01-12 08:00');
      const weeks = await save(client, { frequencyUnit: 'week', frequencyInterval: 2, weekdays: [3] });
      expect(await next(client, weeks, '2026-01-05 00:00')).toBe('2026-01-07 08:00');
      expect(await next(client, weeks, '2026-01-07 08:00')).toBe('2026-01-21 08:00');
      const weekly = await save(client, { frequencyUnit: 'week' });
      expect(await next(client, weekly, '2026-01-05 08:00')).toBe('2026-01-12 08:00');
      // Dia 31: em mês mais curto vale o último dia.
      const months = await save(client, { frequencyUnit: 'month', startsOn: '2026-01-31' });
      expect(await next(client, months, '2026-01-31 08:00')).toBe('2026-02-28 08:00');
      expect(await next(client, months, '2026-02-28 08:00')).toBe('2026-03-31 08:00');
      const quarters = await save(client, { frequencyUnit: 'month', frequencyInterval: 3, startsOn: '2026-01-10' });
      expect(await next(client, quarters, '2026-01-10 08:00')).toBe('2026-04-10 08:00');
      const years = await save(client, { frequencyUnit: 'year', frequencyInterval: 2, startsOn: '2026-03-15' });
      expect(await next(client, years, '2026-03-15 08:00')).toBe('2028-03-15 08:00');
      const ended = await save(client, { endsOn: '2026-01-06' });
      expect(await next(client, ended, '2026-01-06 07:00')).toBe('2026-01-06 08:00');
      expect(await next(client, ended, '2026-01-06 08:00')).toBeNull();
    });
  });
});

describe('geração', () => {
  it('uma tarefa por filial, uma vez só; a próxima ocorrência fica no futuro; só a rotina da API gera', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client);
      const off = await save(client, { isActive: false });
      await client.query("UPDATE task_routine SET next_run_at = now() - interval '1 minute' WHERE id = $1", [off]);
      await expectCode(client, () => client.query('SELECT app.generate_tasks()'), 'FA002');
      expect(await generate(client, id, a.admin)).toBe(2);
      const tasks = (await client.query('SELECT * FROM task WHERE routine_id = $1 ORDER BY branch_id', [id])).rows;
      expect(tasks.map((t) => t.branch_id).sort()).toEqual([a.branch1.id, a.branch2.id].sort());
      expect(tasks[0]).toMatchObject({ status: 'pending', title: 'Conferir a geladeira', points: 10, duration_minutes: 20, role_ids: [counterRole] });
      expect(tasks[0].start_limit_at.getTime() - tasks[0].scheduled_at.getTime()).toBe(30 * 60_000);
      const after = (await client.query('SELECT next_run_at > now() AS future FROM task_routine WHERE id = $1', [id])).rows[0];
      expect(after.future).toBe(true);
      // Nada a gerar de novo; a mesma ocorrência nunca duplica.
      await asWorker(client);
      expect((await client.query('SELECT app.generate_tasks() AS n')).rows[0].n).toBe(0);
      await client.query('UPDATE task_routine SET next_run_at = (SELECT scheduled_at FROM task WHERE id = $2) WHERE id = $1', [id, tasks[0].id]);
      expect((await client.query('SELECT app.generate_tasks() AS n')).rows[0].n).toBe(0);
      // A tarefa guarda a cópia: mudar a rotina não muda a que já nasceu.
      await asPerson(client, a.admin);
      await save(client, { title: 'Outro nome', points: 99 }, id);
      expect((await client.query('SELECT title, points FROM task WHERE id = $1', [tasks[0].id])).rows[0]).toEqual({ title: 'Conferir a geladeira', points: 10 });
    });
  });

  it('de minuto em minuto não empilha: sem iniciar a anterior, não nasce outra naquela filial', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client, { frequencyUnit: 'minute', frequencyInterval: 5, startTime: '00:00', branches: [a.branch1.id] });
      expect(await generate(client, id, a.admin)).toBe(1);
      expect(await generate(client, id, a.admin, "now() - interval '10 seconds'")).toBe(0);
      await asPerson(client, clerk);
      const [task] = (await mine(client)).open.filter((t) => t.routine_id === id);
      await client.query('SELECT app.start_task($1)', [task.id]);
      expect(await generate(client, id, a.admin, "now() - interval '5 seconds'")).toBe(1);
      // A de hora em hora empilha normalmente.
      const hourly = await save(client, { frequencyUnit: 'hour', startTime: '00:00', branches: [a.branch1.id] });
      expect(await generate(client, hourly, a.admin)).toBe(1);
      expect(await generate(client, hourly, a.admin, "now() - interval '10 seconds'")).toBe(1);
    });
  });
});

describe('execução', () => {
  it('quem tem o perfil na filial vê e inicia; quem inicia fica responsável', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client);
      await generate(client, id, clerk);
      let list = await mine(client);
      const task = list.open.find((t) => t.routine_id === id);
      expect(list.open.filter((t) => t.routine_id === id)).toHaveLength(1);
      expect(task).toMatchObject({ branch_id: a.branch1.id, status: 'pending', situation: 'pending', percent: 0, mine: false, started_by_name: null, files: [] });
      await asPerson(client, other);
      const elsewhere = (await mine(client)).open.find((t) => t.routine_id === id);
      expect(elsewhere.branch_id).toBe(a.branch2.id);
      await expectCode(client, () => client.query('SELECT app.start_task($1)', [task.id]), 'FA006');
      await asPerson(client, reviewer);
      expect((await mine(client)).open.filter((t) => t.routine_id === id)).toEqual([]);
      await expectCode(client, () => client.query('SELECT app.start_task($1)', [task.id]), 'FA002');

      await asPerson(client, clerk);
      const started = (await client.query('SELECT app.start_task($1) AS x', [task.id])).rows[0].x;
      expect(started).toMatchObject({ status: 'in_progress', mine: true, started_by: clerk.id, started_by_name: clerk.name });
      expect(new Date(started.due_at).getTime() - new Date(started.started_at).getTime()).toBe(20 * 60_000);
      await expectCode(client, () => client.query('SELECT app.start_task($1)', [task.id]), 'FA278');
      // A colega não vê mais na lista dela e não assume.
      await asPerson(client, colleague);
      list = await mine(client);
      expect(list.open.some((t) => t.id === task.id)).toBe(false);
      await expectCode(client, () => client.query('SELECT app.start_task($1)', [task.id]), 'FA283');
      await expectCode(client, () => call(client, 'save_task', task.id, { answers: {} }), 'FA278');
      await expectCode(client, () => call(client, 'finish_task', task.id, { answers: {} }), 'FA278');
    });
  });

  it('preenche, confere os obrigatórios e finaliza no prazo', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client, { noteRequired: true, photoRequired: true });
      await generate(client, id, clerk);
      const task = (await mine(client)).open.find((t) => t.routine_id === id);
      await client.query('SELECT app.start_task($1)', [task.id]);
      for (const answers of [{ [ITEM_CHECK]: 'sim' }, { [ITEM_NUMBER]: '4' }, { [ITEM_TEXT]: 5 }, { [a.branch1.id]: true }, 'tudo', { [ITEM_TEXT]: 'x'.repeat(1001) }]) {
        await expectCode(client, () => call(client, 'save_task', task.id, { answers }), 'FA281');
      }
      await expectCode(client, () => call(client, 'save_task', task.id, { note: 'x'.repeat(4001) }), 'FA281');
      // Cinco partes: três itens, a observação e a foto.
      let saved = await call(client, 'save_task', task.id, { answers: { [ITEM_CHECK]: true, [ITEM_TEXT]: '  ', [ITEM_NUMBER]: null }, note: ' ' });
      expect(saved).toMatchObject({ percent: 20, answers: { [ITEM_CHECK]: true }, note: null });
      await expectCode(client, () => call(client, 'finish_task', task.id, { answers: { [ITEM_CHECK]: true, [ITEM_NUMBER]: 4.5 }, note: 'Tudo certo' }), 'FA279');
      saved = await call(client, 'save_task', task.id, { answers: { [ITEM_CHECK]: true, [ITEM_NUMBER]: 4.5 }, note: 'Tudo certo' });
      expect(saved.percent).toBe(60);

      // Anexos: tipo e tamanho conferidos; até 10; só de quem está fazendo.
      for (const [kind, type, size] of [['photo', 'image/gif', 10], ['photo', 'video/mp4', 10], ['photo', 'image/jpeg', 10485761], ['audio', 'audio/mpeg', 20971521],
        ['video', 'video/mp4', 104857601], ['planilha', 'image/png', 10], ['photo', 'image/png', 0]]) {
        await expectCode(client, () => addFile(client, task.id, kind, type, size), 'FA280');
      }
      const fileId = await addFile(client, task.id);
      const audioId = await addFile(client, task.id, 'audio', 'audio/mpeg', 20971520);
      await addFile(client, task.id, 'video', 'video/mp4', 104857600);
      expect((await client.query('SELECT app.task_file_info($1) AS x', [fileId])).rows[0].x).toEqual({ content_type: 'image/jpeg', kind: 'photo' });
      await client.query('SELECT app.remove_task_file($1)', [audioId]);
      await expectCode(client, () => client.query('SELECT app.task_file_info($1)', [audioId]), 'FA006');
      for (let n = 0; n < 8; n += 1) await addFile(client, task.id);
      await expectCode(client, () => addFile(client, task.id), 'FA280');
      await asPerson(client, colleague);
      await expectCode(client, () => addFile(client, task.id), 'FA278');
      await expectCode(client, () => client.query('SELECT app.remove_task_file($1)', [fileId]), 'FA278');
      expect((await client.query('SELECT app.task_file_info($1) AS x', [fileId])).rows[0].x.kind).toBe('photo');
      await asPerson(client, other);
      await expectCode(client, () => client.query('SELECT app.task_file_info($1)', [fileId]), 'FA006');

      await asPerson(client, clerk);
      const done = await call(client, 'finish_task', task.id, { answers: { [ITEM_CHECK]: true, [ITEM_NUMBER]: 4.5, [ITEM_TEXT]: 'Ana' }, note: 'Tudo certo' });
      expect(done).toMatchObject({ status: 'done', situation: 'done', percent: 100, finished_late: false, note: 'Tudo certo',
        answers: { [ITEM_CHECK]: true, [ITEM_NUMBER]: 4.5, [ITEM_TEXT]: 'Ana' } });
      expect(done.files).toHaveLength(10);
      await expectCode(client, () => call(client, 'save_task', task.id, { answers: {} }), 'FA278');
      await expectCode(client, () => addFile(client, task.id), 'FA278');
      const list = await mine(client);
      expect(list.open.some((t) => t.id === task.id)).toBe(false);
      expect(list.done.find((t) => t.id === task.id)).toMatchObject({ status: 'done' });
    });
  });

  it('atrasada: ninguém começou na tolerância, ou o prazo venceu; ainda pode ser feita', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client, { items: [], branches: [a.branch1.id] });
      // Nasceu há uma hora: a tolerância de 30 minutos já passou.
      await generate(client, id, clerk, "now() - interval '1 hour'");
      const task = (await mine(client)).open.find((t) => t.routine_id === id);
      expect(task).toMatchObject({ status: 'pending', situation: 'late' });
      await client.query('SELECT app.start_task($1)', [task.id]);
      const done = await call(client, 'finish_task', task.id, {});
      expect(done).toMatchObject({ status: 'done', finished_late: true, percent: 100 });

      // Começou na hora, mas passou do prazo de 20 minutos.
      await generate(client, id, clerk);
      const second = (await mine(client)).open.find((t) => t.routine_id === id);
      await client.query('SELECT app.start_task($1)', [second.id]);
      await client.query("UPDATE task SET due_at = now() - interval '1 minute' WHERE id = $1", [second.id]);
      expect((await mine(client)).open.find((t) => t.id === second.id)).toMatchObject({ status: 'in_progress', situation: 'late' });
      expect(await call(client, 'finish_task', second.id, {})).toMatchObject({ finished_late: true });
    });
  });
});

describe('acompanhamento', () => {
  it('quem acompanha a filial vê as tarefas dela, com o resumo, e cancela com motivo', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const id = await save(client, { items: [] });
      await generate(client, id, clerk);
      const task = (await mine(client)).open.find((t) => t.routine_id === id);
      await client.query('SELECT app.start_task($1)', [task.id]);
      await asPerson(client, reviewer);
      const board = (await client.query("SELECT app.tasks('{}'::jsonb) AS x")).rows[0].x;
      const rows = board.rows.filter((t) => t.routine_id === id);
      expect(rows).toMatchObject([{ id: task.id, branch_id: a.branch1.id, status: 'in_progress', started_by_name: clerk.name, can_review: true }]);
      expect(board.summary.in_progress).toBeGreaterThanOrEqual(1);
      expect((await client.query('SELECT app.tasks($1::jsonb) AS x', [JSON.stringify({ status: 'done' })])).rows[0].x.rows.filter((t) => t.routine_id === id)).toEqual([]);
      for (const filters of [{ status: 'talvez' }, { from: 'ontem' }, { from: '2026-01-10', to: '2026-01-01' }, { from: '2026-01-01', to: '2026-06-01' }, { branch: 'x' }]) {
        await expectCode(client, () => client.query('SELECT app.tasks($1::jsonb)', [JSON.stringify(filters)]), 'FA005');
      }
      await expectCode(client, () => client.query('SELECT app.cancel_task($1, $2)', [task.id, ' ']), 'FA302');
      await client.query('SELECT app.cancel_task($1, $2)', [task.id, 'Loja fechada para inventário']);
      await expectCode(client, () => client.query('SELECT app.cancel_task($1, $2)', [task.id, 'De novo']), 'FA278');
      const cancelled = (await client.query('SELECT app.tasks($1::jsonb) AS x', [JSON.stringify({ status: 'cancelled' })])).rows[0].x.rows.find((t) => t.id === task.id);
      expect(cancelled).toMatchObject({ status: 'cancelled', cancel_reason: 'Loja fechada para inventário', cancelled_by_name: reviewer.name });
      // Quem estava fazendo não continua; quem não acompanha não vê o quadro nem cancela.
      await asPerson(client, clerk);
      await expectCode(client, () => call(client, 'finish_task', task.id, {}), 'FA278');
      await expectCode(client, () => client.query("SELECT app.tasks('{}'::jsonb)"), 'FA002');
      const elsewhere = (await client.query('SELECT id FROM task WHERE routine_id = $1 AND branch_id = $2', [id, a.branch2.id])).rows[0];
      await expectCode(client, () => client.query('SELECT app.cancel_task($1, $2)', [elsewhere.id, 'Não é minha']), 'FA002');
      await asPerson(client, reviewer);
      await expectCode(client, () => client.query('SELECT app.cancel_task($1, $2)', [elsewhere.id, 'Outra filial']), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => client.query('SELECT app.cancel_task($1, $2)', [task.id, 'Outro grupo']), 'FA006');
    });
  });
});
