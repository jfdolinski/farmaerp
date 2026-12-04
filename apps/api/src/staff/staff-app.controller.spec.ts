import { describe, expect, it } from 'vitest';
import { deviceKeyHash, generateLinkCode, linkCodeHash, staffAppMinVersion } from './staff-app.controller.js';

describe('versão mínima do app do funcionário', () => {
  it('sem variável, ou com valor fora do formato, não exige nada', () => {
    expect(staffAppMinVersion({})).toBe('0.0.0');
    expect(staffAppMinVersion({ STAFF_APP_MIN_VERSION: '' })).toBe('0.0.0');
    expect(staffAppMinVersion({ STAFF_APP_MIN_VERSION: 'v2' })).toBe('0.0.0');
    expect(staffAppMinVersion({ STAFF_APP_MIN_VERSION: '1.2' })).toBe('0.0.0');
  });

  it('com a variável no formato, vale ela', () => {
    expect(staffAppMinVersion({ STAFF_APP_MIN_VERSION: ' 1.4.0 ' })).toBe('1.4.0');
  });
});

describe('chave do aparelho', () => {
  it('vira o resumo SHA-256 em hexadecimal', () => {
    expect(deviceKeyHash('a'.repeat(43))).toMatch(/^[0-9a-f]{64}$/);
    expect(deviceKeyHash('a'.repeat(43))).toBe(deviceKeyHash('a'.repeat(43)));
    expect(deviceKeyHash('a'.repeat(43))).not.toBe(deviceKeyHash('b'.repeat(43)));
  });

  it('curta, longa demais, com caractere estranho ou que não é texto é recusada', () => {
    for (const key of ['curta', 'a'.repeat(129), `${'a'.repeat(43)}!`, 42, null, undefined]) {
      expect(() => deviceKeyHash(key)).toThrowError(expect.objectContaining({ code: 'FA005' }));
    }
  });
});

describe('código de vínculo do app', () => {
  it('tem 8 caracteres, sem os que se confundem na leitura, e muda a cada sorteio', () => {
    const codes = new Set(Array.from({ length: 200 }, () => generateLinkCode()));
    expect(codes.size).toBe(200);
    for (const code of codes) expect(code).toMatch(/^[A-HJ-NP-Z2-9]{8}$/);
  });

  it('o resumo ignora minúsculas, espaços e hífen', () => {
    expect(linkCodeHash('K7QM2XRP')).toMatch(/^[0-9a-f]{64}$/);
    expect(linkCodeHash(' k7qm-2xrp ')).toBe(linkCodeHash('K7QM2XRP'));
    expect(linkCodeHash('K7QM2XRP')).not.toBe(linkCodeHash('K7QM2XRQ'));
  });

  it('fora do formato é recusado como código que não vale', () => {
    for (const code of ['', 'K7QM2XR', 'K7QM2XRPP', 'K7QM2XR0', 'K7QM2XRI', 'x'.repeat(41), 42, null, undefined]) {
      expect(() => linkCodeHash(code)).toThrowError(expect.objectContaining({ code: 'FA561' }));
    }
  });
});
