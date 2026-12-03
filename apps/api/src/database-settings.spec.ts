import { describe, expect, it } from 'vitest';
import { beginStatement, idleTransactionTimeoutMs, poolMax, statementTimeoutMs } from './database-settings.js';

describe('configuração das conexões com o banco', () => {
  it('sem variável, usa os padrões', () => {
    expect(poolMax({})).toBe(20);
    expect(statementTimeoutMs({})).toBe(120_000);
    expect(idleTransactionTimeoutMs({})).toBe(300_000);
  });

  it('aceita o valor da variável dentro do intervalo', () => {
    expect(poolMax({ DB_POOL_MAX: '35' })).toBe(35);
    expect(statementTimeoutMs({ DB_STATEMENT_TIMEOUT_MS: '0' })).toBe(0);
    expect(idleTransactionTimeoutMs({ DB_IDLE_TX_TIMEOUT_MS: '30000' })).toBe(30_000);
  });

  it('valor vazio, quebrado, não inteiro ou fora do intervalo volta ao padrão', () => {
    for (const value of ['', '  ', 'muitas', '1', '0', '-5', '12.5', '5000']) {
      expect(poolMax({ DB_POOL_MAX: value }), value).toBe(20);
    }
    expect(statementTimeoutMs({ DB_STATEMENT_TIMEOUT_MS: '-1' })).toBe(120_000);
    expect(statementTimeoutMs({ DB_STATEMENT_TIMEOUT_MS: '1e9' })).toBe(120_000);
  });
});

describe('abertura da transação com o contexto', () => {
  const context = {
    userId: '019a0000-0000-7000-8000-000000000008', traceId: '019a0000-0000-7000-8000-00000000aaaa',
    terminalId: '', worker: '', environment: 'homologation', statementTimeoutMs: 60_000,
  };

  it('é um comando só: BEGIN e todos os valores do contexto', () => {
    const sql = beginStatement(context);
    expect(sql.startsWith('BEGIN; SELECT set_config(')).toBe(true);
    expect(sql).toContain("set_config('app.user_id', '019a0000-0000-7000-8000-000000000008', true)");
    expect(sql).toContain("set_config('application_name', 'api:019a0000-0000-7000-8000-00000000aaaa', true)");
    expect(sql).toContain("set_config('app.environment', 'homologation', true)");
    expect(sql).toContain("set_config('statement_timeout', '60000', true)");
    expect(sql.match(/set_config\(/g)).toHaveLength(7);
    expect(sql.split(';')).toHaveLength(2);
    expect(beginStatement({ ...context, readOnly: true }).startsWith('BEGIN READ ONLY; SELECT set_config(')).toBe(true);
  });

  it('sem rastreio, o nome da aplicação é só api; rotina de fundo vai sem limite de tempo', () => {
    const sql = beginStatement({ ...context, userId: '', traceId: '', worker: 'mail', statementTimeoutMs: 0 });
    expect(sql).toContain("set_config('application_name', 'api', true)");
    expect(sql).toContain("set_config('app.worker', 'mail', true)");
    expect(sql).toContain("set_config('statement_timeout', '0', true)");
  });

  it('aspas, barras e ponto e vírgula nos valores não saem do literal', () => {
    const sql = beginStatement({ ...context, traceId: "x'; DROP TABLE sale; --", terminalId: 'a\\b' });
    expect(sql).toContain("'x''; DROP TABLE sale; --'");
    expect(sql).toContain(" E'a\\\\b'");
    // Continua sendo BEGIN mais um SELECT: nada depois do último parêntese.
    expect(sql.endsWith(', true)')).toBe(true);
  });
});
