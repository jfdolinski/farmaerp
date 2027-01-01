import type { DatabaseService } from '../database.service.js';
import { DvaController } from '../products/dva.controller.js';
import { TerminalDvaController } from './terminal-dva.controller.js';

const ID = '01a23108-8d1f-717c-973b-f32087a7cb16';

function database() {
  const calls: { sql: string; params: unknown[] }[] = [];
  const service = {
    withContext: async (fn: (client: unknown) => Promise<unknown>) =>
      fn({ query: async (sql: string, params: unknown[]) => { calls.push({ sql, params }); return { rows: [{ result: { ok: true } }] }; } }),
  } as unknown as DatabaseService;
  return { calls, service };
}

const code = async (fn: () => unknown) => {
  try {
    await fn();
  } catch (error) {
    return (error as { code?: string }).code;
  }
  return null;
};

describe('desconto DVA no caixa', () => {
  const item = {
    userId: ID, saleRef: ID, competitorId: ID, scope: 'item', productId: ID, quantity: 1.5, ourTotal: 30, competitorPrice: 18.5, amount: 2.25,
  };

  it('reserva do item e da nota: a nota não leva produto nem quantidade', async () => {
    const { calls, service } = database();
    const target = new TerminalDvaController(service);
    await target.reserve(item);
    await target.reserve({ ...item, scope: 'sale', replaces: ID });
    const sent = calls.map((call) => JSON.parse(call.params[0] as string) as Record<string, unknown>);
    expect(sent[0]).toMatchObject({ scope: 'item', product_id: ID, quantity: 1.5, our_total: 30, competitor_price: 18.5, amount: 2.25, replaces: null });
    expect(sent[1]).toMatchObject({ scope: 'sale', product_id: null, quantity: null, replaces: ID });
  });

  it('recusa valores e listas malformados (FA005)', async () => {
    const target = new TerminalDvaController(database().service);
    for (const change of [
      { scope: 'all' }, { quantity: 0 }, { quantity: 1.0001 }, { productId: null }, { amount: 0 }, { amount: 1.001 }, { amount: '5' },
      { competitorPrice: 0 }, { ourTotal: -1 }, { userId: 'x' },
    ]) {
      expect(await code(() => target.reserve({ ...item, ...change }))).toBe('FA005');
    }
    expect(await code(() => target.release({ reservationIds: [] }))).toBe('FA005');
    expect(await code(() => target.release({ reservationIds: ['x'] }))).toBe('FA005');
    expect(await code(() => target.options({ userId: ID }))).toBe('FA005');
  });
});

describe('desconto DVA na retaguarda', () => {
  it('manda o mês como primeiro dia e a verba com o máximo opcional', async () => {
    const { calls, service } = database();
    const target = new DvaController(service);
    await target.panel('2027-01', ID);
    expect(calls[0].params).toEqual(['2027-01-01', ID]);
    await target.budget({ branchIds: [ID], amount: 500 });
    expect(JSON.parse(calls[1].params[0] as string)).toEqual({ branchIds: [ID], amount: 500, maxPerSale: null });
  });

  it('recusa mês, verba e lojas malformados (FA005)', async () => {
    const target = new DvaController(database().service);
    expect(await code(() => target.panel('2027-13'))).toBe('FA005');
    expect(await code(() => target.panel())).toBe('FA005');
    expect(await code(() => target.budget({ branchIds: [ID], amount: 10.001 }))).toBe('FA005');
    expect(await code(() => target.budget({ branchIds: 'todas', amount: 10 }))).toBe('FA005');
    expect(await code(() => target.createCompetitor({ branchIds: [ID], name: ' ' }))).toBe('FA005');
  });
});
