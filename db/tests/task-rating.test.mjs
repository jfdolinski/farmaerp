import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Tarefas, entrega 2: avaliação do gerente (1 a 5 estrelas), pontos e ranking do mês.

let a;
let b;
let clerk;      // perfil "Balcão" na filial 1
let colleague;  // o mesmo perfil na filial 1
let reviewer;   // acompanha a filial 1, sem o perfil
let both;       // acompanha a filial 1 e também tem o perfil
let counterRole;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asWorker = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'tasks', true)");
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [user.id]);
const save = (client, changes = {}) =>
  client.query('SELECT app.save_task_routine(NULL, $1::jsonb) AS id', [JSON.stringify({
    title: 'Limpar o balcão', roles: [counterRole], branches: [a.branch1.id], frequencyUnit: 'minute', frequencyInterval: 90, startTime: '00:00',
    weekdays: [], startsOn: '2026-01-05', startTolerance: 30, duration: 20, points: 10, items: [], ...changes,
  })]).then((r) => r.rows[0].id);
let occurrence = 0;
/** Põe a rotina para gerar agora (cada vez em um instante diferente: a ocorrência é única) e roda a rotina da API. */
async function generate(client, routineId) {
  occurrence += 1;
  await client.query("UPDATE task_routine SET next_run_at = now() - make_interval(secs => $2) WHERE id = $1", [routineId, occurrence]);
  await asWorker(client);
  await client.query('SELECT app.generate_tasks()');
}
/** Gera uma tarefa da rotina e a pessoa faz do começo ao fim; devolve a tarefa finalizada. */
async function done(client, routineId, person, { late = false } = {}) {
  await generate(client, routineId);
  await asPerson(client, person);
  const task = (await client.query('SELECT app.my_tasks() AS x')).rows[0].x.open.find((t) => t.routine_id === routineId && t.status === 'pending');
  await client.query('SELECT app.start_task($1)', [task.id]);
  if (late) await client.query("UPDATE task SET due_at = now() - interval '1 minute' WHERE id = $1", [task.id]);
  return (await client.query("SELECT app.finish_task($1, '{}'::jsonb) AS x", [task.id])).rows[0].x;
}
const rate = (client, id, rating, comment = null) => client.query('SELECT app.rate_task($1, $2, $3) AS x', [id, rating, comment]).then((r) => r.rows[0].x);
const ranking = (client, filters = {}) => client.query('SELECT app.task_ranking($1::jsonb) AS x', [JSON.stringify(filters)]).then((r) => r.rows[0].x);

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
  reviewer = await userWith('Gerente', a.branch1, { codes: ['tasks.review'] });
  both = await userWith('Gerente do balcão', a.branch1, { codes: ['tasks.review'] });
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [both.id, counterRole, a.branch1.id]);
});

afterAll(closePools);

describe('avaliação', () => {
  it('o gerente da filial avalia a tarefa finalizada de outra pessoa e pode corrigir a nota', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const routineId = await save(client);
      const task = await done(client, routineId, clerk);
      expect(task).toMatchObject({ status: 'done', rating: null, score: 10 });

      // Quem fez, o colega e outro grupo não avaliam.
      await expectCode(client, () => rate(client, task.id, 5), 'FA002');
      await asPerson(client, colleague);
      await expectCode(client, () => rate(client, task.id, 5), 'FA002');
      await asPerson(client, b.admin);
      await expectCode(client, () => rate(client, task.id, 5), 'FA006');

      await asPerson(client, reviewer);
      for (const rating of [0, 6, null]) await expectCode(client, () => rate(client, task.id, rating), 'FA290');
      await expectCode(client, () => rate(client, task.id, 4, 'x'.repeat(1001)), 'FA290');
      expect(await rate(client, task.id, 4, '  Faltou o canto.  ')).toMatchObject({ rating: 4, rating_comment: 'Faltou o canto.', rated_by_name: reviewer.name, score: 8 });
      expect(await rate(client, task.id, 5)).toMatchObject({ rating: 5, rating_comment: null, score: 10 });
      // A pessoa vê a nota e os pontos nas suas tarefas.
      await asPerson(client, clerk);
      const mine = (await client.query('SELECT app.my_tasks() AS x')).rows[0].x;
      expect(mine.done.find((t) => t.id === task.id)).toMatchObject({ rating: 5, score: 10 });
      expect(Number(mine.month.points)).toBeGreaterThanOrEqual(10);
      expect(mine.month.done).toBeGreaterThanOrEqual(1);
    });
  });

  it('só a finalizada é avaliada, e nunca por quem a fez', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const routineId = await save(client);
      const own = await done(client, routineId, both);
      await expectCode(client, () => rate(client, own.id, 5), 'FA292');
      await generate(client, routineId);
      await asPerson(client, reviewer);
      const pending = (await client.query("SELECT id FROM task WHERE routine_id = $1 AND status = 'pending'", [routineId])).rows[0];
      await expectCode(client, () => rate(client, pending.id, 5), 'FA291');
      // A nota não entra por fora em tarefa que não foi finalizada.
      await expectCode(client, () => client.query('UPDATE task SET rating = 5, rated_at = now(), rated_by = $2 WHERE id = $1', [pending.id, reviewer.id]), 'FA290');
    });
  });
});

describe('pontos e ranking', () => {
  it('pontos: no prazo vale tudo, com atraso metade, vezes a nota; o ranking soma por pessoa no mês', async () => {
    await asOwner(async (client) => {
      await asPerson(client, a.admin);
      const routineId = await save(client, { points: 20 });
      const onTime = await done(client, routineId, clerk);
      const late = await done(client, routineId, clerk, { late: true });
      const other = await done(client, routineId, colleague);
      expect(late).toMatchObject({ finished_late: true, score: 10 });

      await asPerson(client, reviewer);
      const before = await ranking(client);
      const of = (data, user) => data.rows.find((row) => row.user_id === user.id);
      expect(of(before, clerk)).toMatchObject({ name: clerk.name, done: 2, on_time: 1, late: 1, rated: 0, average_rating: null, points: 30 });
      expect(of(before, colleague)).toMatchObject({ done: 1, points: 20 });
      expect(before.unrated).toBeGreaterThanOrEqual(3);
      expect(before.rows.findIndex((row) => row.user_id === clerk.id)).toBeLessThan(before.rows.findIndex((row) => row.user_id === colleague.id));

      await rate(client, onTime.id, 3);
      await rate(client, late.id, 4);
      await rate(client, other.id, 5);
      const after = await ranking(client, { branch: a.branch1.id });
      // 20 x 3/5 = 12; 20 x 50% x 4/5 = 8.
      expect(of(after, clerk)).toMatchObject({ rated: 2, average_rating: 3.5, points: 20 });
      expect(of(after, colleague)).toMatchObject({ rated: 1, average_rating: 5, points: 20 });
      expect(after.branches.map((branch) => branch.id)).toEqual([a.branch1.id]);

      // Outro mês e outra filial não misturam; filtro estragado é recusado.
      expect((await ranking(client, { month: '2020-01' })).rows).toEqual([]);
      for (const filters of [{ month: '2026-13' }, { month: 'janeiro' }, { branch: 'x' }]) await expectCode(client, () => ranking(client, filters), 'FA005');
      expect((await ranking(client, { branch: a.branch2.id })).rows).toEqual([]);

      // A equipe vê o ranking da filial onde trabalha, sem os atrasos e as notas dos colegas.
      await asPerson(client, clerk);
      const team = await ranking(client);
      expect(team).toMatchObject({ detailed: false, me: clerk.id, unrated: 0 });
      expect(team.branches.map((branch) => branch.id)).toEqual([a.branch1.id]);
      expect(of(team, clerk)).toEqual({ user_id: clerk.id, name: clerk.name, done: 2, points: 20 });
      expect(of(team, colleague)).toEqual({ user_id: colleague.id, name: colleague.name, done: 1, points: 20 });
      // Filial que a pessoa não acessa fica de fora; quem acompanha continua com o detalhe.
      expect((await ranking(client, { branch: a.branch2.id })).rows).toEqual([]);
      await asPerson(client, reviewer);
      expect(await ranking(client)).toMatchObject({ detailed: true, me: reviewer.id });
      await client.query("SELECT set_config('app.user_id', '', true)");
      await expectCode(client, () => ranking(client), 'FA002');
    });
  });
});
