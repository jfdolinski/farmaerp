import type { DatabaseService } from '../database.service.js';
import { saleSearchFilter, TerminalSaleSearchController } from './terminal-sale-search.controller.js';

const USER = '01a23108-8d1f-717c-973b-f32087a7cb16';
const SALE = '01a23108-8d1f-717c-973b-f32087a7cb17';
const range = { from: '2026-12-01T03:00:00.000Z', to: '2026-12-02T03:00:00.000Z' };

function controller() {
  const calls: { sql: string; params: unknown[] }[] = [];
  const database = {
    withContext: async (fn: (client: unknown) => Promise<unknown>) =>
      fn({ query: async (sql: string, params: unknown[]) => { calls.push({ sql, params }); return { rows: [{ result: { ok: true } }] }; } }),
  } as unknown as DatabaseService;
  return { calls, target: new TerminalSaleSearchController(database) };
}

const code = (fn: () => unknown) => {
  try {
    fn();
  } catch (error) {
    return (error as { code?: string }).code;
  }
  return null;
};

describe('consulta de vendas do caixa', () => {
  it('monta o filtro: listas por vírgula, vazias são "todos", limite opcional', () => {
    expect(saleSearchFilter({ ...range })).toEqual({ ...range, types: [], statuses: [] });
    expect(saleSearchFilter({ ...range, types: 'nfce,quote', statuses: 'canceled', limit: '50' }))
      .toEqual({ ...range, types: ['nfce', 'quote'], statuses: ['canceled'], limit: 50 });
    expect(saleSearchFilter({ ...range, types: '' }).types).toEqual([]);
  });

  it('recusa data, lista e limite malformados (FA005)', () => {
    for (const query of [
      { to: range.to },
      { ...range, from: 'ontem' },
      { ...range, types: 'nfce;drop' },
      { ...range, types: ['nfce'] },
      { ...range, statuses: 'a,'.repeat(60) },
      { ...range, limit: '1.5' },
    ]) {
      expect(code(() => saleSearchFilter(query as Record<string, unknown>))).toBe('FA005');
    }
  });

  it('passa quem está no caixa e o filtro ao banco', async () => {
    const { calls, target } = controller();
    expect(await target.list({ ...range, userId: USER, types: 'quote' })).toEqual({ ok: true });
    expect(calls[0].sql).toContain('app.pdv_sales_search');
    expect(calls[0].params[0]).toBe(USER);
    expect(JSON.parse(calls[0].params[1] as string)).toEqual({ ...range, types: ['quote'], statuses: [] });
    expect(code(() => target.list({ ...range }))).toBe('FA005');
  });

  it('detalhe: só venda ou orçamento, com ids válidos', async () => {
    const { calls, target } = controller();
    await target.detail('quote', SALE, USER);
    expect(calls[0].params).toEqual([USER, 'quote', SALE]);
    expect(code(() => target.detail('nota', SALE, USER))).toBe('FA005');
    expect(code(() => target.detail('sale', 'x', USER))).toBe('FA005');
    expect(code(() => target.detail('sale', SALE, undefined))).toBe('FA005');
  });
});
