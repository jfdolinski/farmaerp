import type { DatabaseService } from '../database.service.js';
import { separationStatuses, TerminalSeparationController } from './terminal-separation.controller.js';

const USER = '01a23108-8d1f-717c-973b-f32087a7cb16';
const QUOTE = '01a23108-8d1f-717c-973b-f32087a7cb17';
const BOSS = '01a23108-8d1f-717c-973b-f32087a7cb18';

function controller() {
  const calls: { sql: string; params: unknown[] }[] = [];
  const database = {
    withContext: async (fn: (client: unknown) => Promise<unknown>) =>
      fn({ query: async (sql: string, params: unknown[]) => { calls.push({ sql, params }); return { rows: [{ r: { ok: true } }] }; } }),
  } as unknown as DatabaseService;
  return { calls, target: new TerminalSeparationController(database) };
}

const code = async (fn: () => unknown) => {
  try {
    await fn();
  } catch (error) {
    return (error as { code?: string }).code;
  }
  return null;
};

describe('separação no PDV', () => {
  it('andamentos da lista: vazio é todos; só os conhecidos', async () => {
    expect(separationStatuses(undefined)).toBeNull();
    expect(separationStatuses('')).toBeNull();
    expect(separationStatuses('pending,ready')).toEqual(['pending', 'ready']);
    for (const value of ['sold', 'pending,', ['pending'], 'a'.repeat(101)]) {
      expect(await code(() => separationStatuses(value)), String(value)).toBe('FA005');
    }
  });

  it('chama o banco com quem está no terminal', async () => {
    const { calls, target } = controller();
    await target.list(USER, 'pending');
    await target.detail(QUOTE, USER);
    await target.claim(QUOTE, { userId: USER, takeOver: true });
    await target.claim(QUOTE, { userId: USER });
    expect(await target.unclaim(QUOTE, { userId: USER })).toEqual({ status: 'pending' });
    await target.conclude(QUOTE, { userId: USER, items: [{ product_id: QUOTE, quantity: '1' }], complete: false, releaseUserId: BOSS });
    await target.conclude(QUOTE, { userId: USER, items: [], complete: true, events: [{ kind: 'reset', at: 'x' }] });
    expect(await target.cancel(QUOTE, { userId: USER, reason: 'Produto em falta' })).toEqual({ status: 'cancelled' });
    expect(calls.map((c) => [c.sql.match(/app\.(\w+)/)?.[1], c.params])).toEqual([
      ['pdv_separation_list', [USER, ['pending']]],
      ['pdv_separation_detail', [USER, QUOTE]],
      ['pdv_separation_claim', [USER, QUOTE, true]],
      ['pdv_separation_claim', [USER, QUOTE, false]],
      ['pdv_separation_unclaim', [USER, QUOTE]],
      ['pdv_separation_conclude', [USER, QUOTE, JSON.stringify({ items: [{ product_id: QUOTE, quantity: '1' }], complete: false, events: [], release_user_id: BOSS })]],
      ['pdv_separation_conclude', [USER, QUOTE, JSON.stringify({ items: [], complete: true, events: [{ kind: 'reset', at: 'x' }] })]],
      ['pdv_separation_cancel', [USER, QUOTE, 'Produto em falta']],
    ]);
  });

  it('recusa identificadores e campos malformados (FA005)', async () => {
    const { calls, target } = controller();
    expect(await code(() => target.list('x', undefined))).toBe('FA005');
    expect(await code(() => target.detail('x', USER))).toBe('FA005');
    expect(await code(() => target.claim(QUOTE, { userId: USER, takeOver: 'sim' }))).toBe('FA005');
    expect(await code(() => target.conclude(QUOTE, { userId: USER, items: [], complete: true, releaseUserId: 'x' }))).toBe('FA005');
    expect(await code(() => target.cancel(QUOTE, { userId: USER, reason: 3 }))).toBe('FA005');
    expect(await code(() => target.cancel(QUOTE, { userId: USER, reason: 'x'.repeat(501) }))).toBe('FA005');
    expect(calls).toEqual([]);
  });
});
