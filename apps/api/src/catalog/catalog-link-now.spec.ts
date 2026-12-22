import { describe, expect, it, vi } from 'vitest';
import { CatalogSyncService } from './catalog-sync.service.js';

// Vínculo na hora depois de salvar: só consulta o principal, nunca falha e não segura o salvamento.

function service(code: string | null) {
  const calls: string[] = [];
  const db = {
    query: vi.fn(async (sql: string) => {
      calls.push(sql);
      return { rows: sql.includes('catalog_link_code') ? [{ code }] : [{}] };
    }),
  };
  const database = { withContext: vi.fn(async (fn: (client: typeof db) => unknown) => fn(db)) };
  const warn = vi.fn();
  const logger = { pino: { warn, info: vi.fn() } };
  const sync = new CatalogSyncService(database as never, logger as never, {} as never);
  return { sync, calls, warn };
}

describe('vínculo com o Catálogo na hora', () => {
  it('sem código que a rotina vincularia: não consulta o Catálogo', async () => {
    const { sync, calls } = service(null);
    const search = vi.spyOn(sync, 'search');
    await sync.linkNow('p1');
    expect(search).not.toHaveBeenCalled();
    expect(calls.some((sql) => sql.includes('catalog_link_product'))).toBe(false);
  });

  it('consulta o código principal e vincula; Catálogo fora do ar ainda tenta com o guardado', async () => {
    const { sync, calls } = service('7891234567895');
    const search = vi.spyOn(sync, 'search').mockRejectedValue(new Error('fora do ar'));
    await sync.linkNow('p1');
    expect(search).toHaveBeenCalledWith('7891234567895');
    expect(calls.filter((sql) => sql.includes('catalog_link_product'))).toHaveLength(1);
  });

  it('Catálogo lento: devolve no tempo máximo e não lança', async () => {
    const { sync } = service('7891234567895');
    vi.spyOn(sync, 'search').mockImplementation(() => new Promise(() => undefined));
    const started = Date.now();
    await expect(sync.linkNow('p1', 50)).resolves.toBeUndefined();
    expect(Date.now() - started).toBeLessThan(1000);
  });

  it('erro no banco fica só no log, sem dados do produto', async () => {
    const { sync, warn } = service(null);
    (sync as unknown as { database: { withContext: () => Promise<never> } }).database.withContext = () => Promise.reject(new Error('código 7891234567895'));
    await expect(sync.linkNow('p1')).resolves.toBeUndefined();
    expect(JSON.stringify(warn.mock.calls)).not.toContain('7891234567895');
  });
});
