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
    // Todas as lojas: só com allBranches=1; 0 é o de sempre (a filial do caixa).
    expect(saleSearchFilter({ ...range, allBranches: '1' })).toEqual({ ...range, types: [], statuses: [], all_branches: true });
    expect(saleSearchFilter({ ...range, allBranches: '0' })).toEqual({ ...range, types: [], statuses: [] });
  });

  it('recusa data, lista e limite malformados (FA005)', () => {
    for (const query of [
      { to: range.to },
      { ...range, from: 'ontem' },
      { ...range, types: 'nfce;drop' },
      { ...range, types: ['nfce'] },
      { ...range, statuses: 'a,'.repeat(60) },
      { ...range, limit: '1.5' },
      { ...range, allBranches: 'sim' },
      { ...range, allBranches: ['1'] },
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

  it('impressão da venda: 2ª via da nota ou cupom de conferência, pela função do banco', async () => {
    const { calls, target } = controller();
    expect(await target.print(SALE, 'reprint', USER)).toEqual({ ok: true });
    expect(calls[0].sql).toContain('app.pdv_sale_reprint($1, $2)');
    expect(calls[0].params).toEqual([USER, SALE]);
    await target.print(SALE, 'check-coupon', USER);
    expect(calls[1].sql).toContain('app.pdv_sale_check_coupon($1, $2)');
    for (const print of ['nota', 'toString', '__proto__', 'constructor']) {
      expect(code(() => target.print(SALE, print, USER)), print).toBe('FA005');
    }
    expect(code(() => target.print('x', 'reprint', USER))).toBe('FA005');
    expect(code(() => target.print(SALE, 'reprint', undefined))).toBe('FA005');
    expect(calls).toHaveLength(2);
  });
});
