import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// 0348: motivos padrão das telas, do cliente e da Plataforma.
let a;
let b;
let platform;

async function asUser(user, sql, params = []) {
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
const list = (user = a.admin, isPlatform = false) => asUser(user, 'SELECT * FROM app.list_standard_reasons($1)', [isPlatform]);
const options = (user = a.admin, isPlatform = false) => asUser(user, 'SELECT * FROM app.standard_reasons($1)', [isPlatform]);
const save = async (data, { id = null, user = a.admin, isPlatform = false } = {}) =>
  (await asUser(user, 'SELECT app.save_standard_reason($1, $2, $3::jsonb) AS id', [
    isPlatform, id, JSON.stringify({ places: ['stock.movement'], defaultPlaces: [], active: true, ...data })]))[0].id;
const find = async (id, user = a.admin) => (await list(user)).find((row) => row.id === id);
const text = () => `Motivo ${randomBytes(6).toString('hex')}`;
const refused = (promise, code) => expect(promise).rejects.toSatisfy(hasCode(code));

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows } = await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Plataforma motivos') RETURNING id", [b.group.id]);
  platform = rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(closePools);

describe('motivos padrão', () => {
  it('cliente novo já começa com motivos; só a sangria e o suprimento vêm marcados', async () => {
    const rows = await list();
    expect(rows.length).toBeGreaterThan(20);
    expect(rows.flatMap((row) => row.default_places).sort()).toEqual(['cash.supply', 'cash.withdrawal']);
    // Os da Sefaz cabem no mínimo dela.
    const sefaz = rows.filter((row) => row.places.some((place) => ['nfce.cancel', 'nfe.cancel', 'fiscal.void'].includes(place)));
    expect(sefaz.length).toBeGreaterThan(2);
    for (const row of sefaz) expect(row.reason.length, row.reason).toBeGreaterThanOrEqual(15);
  });

  it('grava em maiúsculas, sem repetir, e altera', async () => {
    const reason = text();
    const id = await save({ reason: `  ${reason} ` });
    expect(await find(id)).toMatchObject({ reason: reason.toUpperCase(), places: ['stock.movement'], default_places: [], active: true });
    await refused(save({ reason: reason.toLowerCase() }), 'FA437');
    await save({ reason, places: ['*'], defaultPlaces: ['task.cancel'], active: false }, { id });
    expect(await find(id)).toMatchObject({ places: ['*'], default_places: ['task.cancel'], active: false });
    // O mesmo texto em outro cliente pode.
    await save({ reason }, { user: b.admin });
  });

  it('um padrão por tela: marcar um tira a marca do anterior, e só daquela tela', async () => {
    const first = await save({ reason: text(), places: ['credit.limit', 'credit.debit'], defaultPlaces: ['credit.limit', 'credit.debit'] });
    const second = await save({ reason: text(), places: ['credit.limit'], defaultPlaces: ['credit.limit'] });
    expect((await find(first)).default_places).toEqual(['credit.debit']);
    expect((await find(second)).default_places).toEqual(['credit.limit']);
    // Desativado não tira a marca de ninguém.
    await save({ reason: text(), places: ['credit.limit'], defaultPlaces: ['credit.limit'], active: false });
    expect((await find(second)).default_places).toEqual(['credit.limit']);
    // Reativar passa a valer.
    await save({ reason: (await find(first)).reason, places: ['credit.limit'], defaultPlaces: ['credit.limit'] }, { id: first });
    expect((await find(second)).default_places).toEqual([]);
  });

  it('dados fora do formato: FA438', async () => {
    for (const bad of [
      { reason: 'AB' }, { reason: 'x'.repeat(256) }, { reason: ' ' }, { reason: null }, { places: [] }, { places: ['Tela Nova'] }, { places: ['*', 'stock.movement'] },
      { places: 'stock.movement' }, { places: ['a b'] }, { places: [''] }, { defaultPlaces: ['task.cancel'] }, { places: [null] }, { active: 'sim' },
    ]) await refused(save({ reason: text(), ...bad }), 'FA438');
  });

  it('todo usuário lê os motivos ativos do seu grupo; cadastrar exige a permissão', async () => {
    const reason = text().toUpperCase();
    const id = await save({ reason });
    const { rows: [plain] } = await ownerPool.query("INSERT INTO user_account (economic_group_id, name) VALUES ($1, 'Sem perfil') RETURNING id", [a.group.id]);
    expect((await options(plain)).map((row) => row.reason)).toContain(reason);
    await refused(list(plain), 'FA002');
    await refused(save({ reason: text() }, { user: plain }), 'FA002');
    await save({ reason, active: false }, { id });
    expect((await options(plain)).map((row) => row.reason)).not.toContain(reason);
    // Outro cliente não vê nem altera.
    expect((await list(b.admin)).some((row) => row.id === id)).toBe(false);
    await refused(save({ reason: text() }, { id, user: b.admin }), 'FA006');
    expect(await asUser(b.admin, 'SELECT id FROM v_standard_reason WHERE id = $1', [id])).toEqual([]);
  });

  it('os da Plataforma são só do administrador dela', async () => {
    await refused(options(a.admin, true), 'FA002');
    await refused(save({ reason: text(), places: ['platform.enter'] }, { isPlatform: true }), 'FA002');
    const id = await save({ reason: text(), places: ['platform.enter'] }, { user: platform, isPlatform: true });
    expect((await options(platform, true)).some((row) => row.places.includes('platform.enter'))).toBe(true);
    expect((await list(platform, true)).some((row) => row.id === id)).toBe(true);
    expect((await list()).some((row) => row.id === id)).toBe(false);
    expect(await asUser(a.admin, 'SELECT id FROM v_standard_reason WHERE economic_group_id IS NULL')).toEqual([]);
  });

  it('não é apagado, só desativado', async () => {
    const id = await save({ reason: text() });
    await expect(ownerPool.query('UPDATE standard_reason SET deleted_at = now() WHERE id = $1', [id])).rejects.toThrow();
  });
});
