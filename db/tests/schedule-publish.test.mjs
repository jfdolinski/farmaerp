import { createHash, randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Escala, entrega 4: publicar a grade (o que a equipe vê), o histórico de publicações, "Minha escala" e o aviso.

let a;
let manager;   // schedule.manage na filial 1
let ana;       // duas pessoas do perfil "Balcão" na filial 1
let bia;
let counterRole;
let morning;

const tag = () => randomBytes(4).toString('hex');
const iso = (date) => date.toISOString().slice(0, 10);
const addDays = (text, days) => {
  const date = new Date(`${text}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() + days);
  return iso(date);
};
const today = new Date();
const MONDAY = addDays(iso(today), ((8 - today.getUTCDay()) % 7) + 7);
const SUNDAY = addDays(MONDAY, 6);

const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true)", [user?.id ?? '']);
const setEntry = (client, user, date, data) =>
  client.query('SELECT app.set_schedule_entry($1, $2, $3, $4::jsonb)', [a.branch1.id, user.id, date, JSON.stringify(data)]);
const publish = (client, from = MONDAY, to = SUNDAY) =>
  client.query('SELECT app.publish_schedule($1, $2, $3) AS x', [a.branch1.id, from, to]).then((r) => r.rows[0].x);
const grid = (client) => client.query('SELECT app.schedule_grid($1, $2, 7) AS x', [a.branch1.id, MONDAY]).then((r) => r.rows[0].x);
/** A escala que a pessoa vê, lida como ela. */
async function mine(client, user, from = MONDAY, days = 7) {
  await asPerson(client, user);
  const data = (await client.query('SELECT app.my_schedule($1, $2) AS x', [from, days])).rows[0].x;
  await asPerson(client, manager);
  return data;
}

async function userWith(name, branch, { role = null, codes = [] } = {}) {
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${name} ${tag()}`])).rows[0];
  const roleId = role ?? (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `${name} ${tag()}`])).rows[0].id;
  if (codes.length > 0) await ownerPool.query('INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)', [roleId, codes]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, roleId, branch.id]);
  return user;
}

async function prepare(client) {
  await asPerson(client, manager);
  morning = (await client.query('SELECT app.save_schedule_shift(NULL, $1, $2::jsonb) AS id', [a.branch1.id, JSON.stringify({
    roleId: counterRole, name: 'Manhã', period: 'morning', startTime: '08:00', endTime: '14:00', breakMinutes: 60, breakStart: '11:00',
  })])).rows[0].id;
}

beforeAll(async () => {
  ({ a } = await createFixtures());
  counterRole = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Balcão ${tag()}`])).rows[0].id;
  manager = await userWith('GERENTE', a.branch1, { codes: ['schedule.manage'] });
  ana = await userWith('Ana', a.branch1, { role: counterRole });
  bia = await userWith('Bia', a.branch1, { role: counterRole });
});

afterAll(closePools);

describe('publicação da escala', () => {
  it('a equipe só vê o que foi publicado; a grade diz o que mudou; a nova publicação mexe só no que mudou', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning });
      await setEntry(client, ana, addDays(MONDAY, 1), { kind: 'off' });
      await setEntry(client, bia, MONDAY, { kind: 'work', shiftId: morning });

      expect((await mine(client, ana)).days).toEqual([]);
      expect((await grid(client)).publication).toEqual({ pending: 3, last_at: null });

      const first = await publish(client);
      expect(first).toMatchObject({ people: 2, days: 3 });
      const seen = await mine(client, ana);
      expect(seen).toMatchObject({ from: MONDAY, to: SUNDAY });
      expect(seen.published_at).not.toBeNull();
      expect(seen.days).toHaveLength(2);
      expect(seen.days[0]).toMatchObject({
        date: MONDAY, branch_id: a.branch1.id, branch_name: a.branch1.name, kind: 'work', shift_name: 'MANHÃ',
        start_time: '08:00', end_time: '14:00', break_minutes: 60, break_start: '11:00',
      });
      expect(seen.days[0].role_name).toMatch(/^BALCÃO/);
      expect(seen.days[1]).toMatchObject({ date: addDays(MONDAY, 1), kind: 'off', start_time: null, shift_name: null });
      const after = (await grid(client)).publication;
      expect(after.pending).toBe(0);
      expect(after.last_at).not.toBeNull();

      // O gerente mexe: muda o almoço da Ana na segunda e tira a folga da terça. A Ana continua vendo o publicado.
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning, breakStart: '12:00' });
      await setEntry(client, ana, addDays(MONDAY, 1), { kind: 'clear' });
      expect((await mine(client, ana)).days.map((day) => [day.date, day.break_start])).toEqual([[MONDAY, '11:00'], [addDays(MONDAY, 1), null]]);
      expect((await grid(client)).publication.pending).toBe(2);

      // Só a Ana mudou: a segunda publicação não toca na linha da Bia.
      const second = await publish(client);
      expect(second).toMatchObject({ people: 1, days: 2 });
      expect((await mine(client, ana)).days.map((day) => [day.date, day.break_start])).toEqual([[MONDAY, '12:00']]);
      const rows = (await client.query(
        'SELECT user_id, publication_id, deleted_at IS NULL AS live FROM schedule_published WHERE branch_id = $1 ORDER BY created_at, id', [a.branch1.id])).rows;
      expect(rows.filter((row) => row.live).map((row) => [row.user_id, row.publication_id]).sort()).toEqual(
        [[ana.id, second.id], [bia.id, first.id]].sort());
      // Nada é apagado: as linhas antigas ficam encerradas, e as duas publicações ficam no histórico.
      expect(rows.filter((row) => !row.live)).toHaveLength(2);
      const history = (await client.query('SELECT published_by, people, from_date::text, to_date::text FROM schedule_publication WHERE branch_id = $1 ORDER BY created_at, id', [a.branch1.id])).rows;
      expect(history).toEqual([
        { published_by: manager.id, people: 2, from_date: MONDAY, to_date: SUNDAY },
        { published_by: manager.id, people: 1, from_date: MONDAY, to_date: SUNDAY },
      ]);
      // Publicar sem mudança registra a publicação e não avisa ninguém.
      expect(await publish(client)).toMatchObject({ people: 0, days: 0 });
    });
  });

  it('avisa no celular só quem teve a escala alterada e tem aparelho com aviso', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      // A Ana tem o app com aviso ligado; a Bia não.
      const tokenHash = createHash('sha256').update(randomBytes(16)).digest('hex');
      await client.query('INSERT INTO user_session (user_id, token_hash, long_lived, last_seen_at) VALUES ($1, $2, true, now())', [ana.id, tokenHash]);
      await asPerson(client, ana);
      await client.query('SELECT app.register_push_device($1, $2)', [tokenHash, `endereco-de-aviso-${randomBytes(24).toString('hex')}`]);
      await asPerson(client, manager);
      await setEntry(client, ana, MONDAY, { kind: 'work', shiftId: morning });
      await setEntry(client, bia, MONDAY, { kind: 'work', shiftId: morning });
      const { id } = await publish(client);

      const notices = (await client.query("SELECT n.user_id, n.reference_id, n.status, app.push_still_wanted(n) AS wanted FROM push_notification n WHERE n.kind = 'schedule' AND n.user_id = ANY ($1)", [[ana.id, bia.id]])).rows;
      expect(notices).toEqual([{ user_id: ana.id, reference_id: id, status: 'pending', wanted: true }]);
      // Sem mudança para a Ana, a nova publicação não gera outro aviso.
      await client.query("UPDATE push_notification SET status = 'sent', finished_at = now() WHERE kind = 'schedule' AND user_id = $1", [ana.id]);
      await setEntry(client, bia, MONDAY, { kind: 'off' });
      await publish(client);
      expect((await client.query("SELECT count(*)::int AS n FROM push_notification WHERE kind = 'schedule' AND user_id = $1", [ana.id])).rows[0].n).toBe(1);
    });
  });

  it('recusa período inválido e quem não administra a escala; minha escala pede a pessoa logada', async () => {
    await asOwner(async (client) => {
      await prepare(client);
      await expectCode(client, () => publish(client, SUNDAY, MONDAY), 'FA318');
      await expectCode(client, () => publish(client, MONDAY, addDays(MONDAY, 62)), 'FA318');
      await expectCode(client, () => publish(client, MONDAY, null), 'FA318');
      await asPerson(client, ana);
      await expectCode(client, () => publish(client), 'FA002');
      await expectCode(client, () => client.query('SELECT app.my_schedule($1, 0)', [MONDAY]), 'FA317');
      await expectCode(client, () => client.query('SELECT app.my_schedule($1, 63)', [MONDAY]), 'FA317');
      // Sem data, começa em hoje.
      expect((await client.query('SELECT app.my_schedule(NULL, 14) AS x')).rows[0].x.days).toEqual([]);
      await asPerson(client, null);
      await expectCode(client, () => client.query('SELECT app.my_schedule($1, 7)', [MONDAY]), 'FA002');
    });
  });
});

describe('quem vê o publicado', () => {
  it('cada pessoa lê a própria escala publicada; o histórico é de quem administra a escala', async () => {
    const day = addDays(MONDAY, 3);
    const publication = (await ownerPool.query(
      'INSERT INTO schedule_publication (economic_group_id, branch_id, from_date, to_date, published_by, people) VALUES ($1, $2, $3, $3, $4, 1) RETURNING id',
      [a.group.id, a.branch1.id, day, manager.id])).rows[0].id;
    await ownerPool.query(
      "INSERT INTO schedule_published (economic_group_id, branch_id, user_id, work_date, publication_id, kind) VALUES ($1, $2, $3, $4, $5, 'off')",
      [a.group.id, a.branch1.id, ana.id, day, publication]);
    const count = (user, view) => asUser(user.id, (client) => client.query(`SELECT count(*)::int AS n FROM ${view} WHERE branch_id = $1`, [a.branch1.id]).then((r) => r.rows[0].n));
    expect(await count(ana, 'v_schedule_published')).toBe(1);
    expect(await count(bia, 'v_schedule_published')).toBe(0);
    expect(await count(manager, 'v_schedule_published')).toBe(1);
    expect(await count(manager, 'v_schedule_publication')).toBe(1);
    expect(await count(ana, 'v_schedule_publication')).toBe(0);
    // E a função devolve o mesmo para a própria pessoa.
    const seen = await asUser(ana.id, (client) => client.query('SELECT app.my_schedule($1, 1) AS x', [day]).then((r) => r.rows[0].x));
    expect(seen.days).toMatchObject([{ date: day, kind: 'off' }]);
    // O publicado não é editado.
    await expect(ownerPool.query("UPDATE schedule_published SET kind = 'sick' WHERE publication_id = $1", [publication])).rejects.toThrow();
  });
});
