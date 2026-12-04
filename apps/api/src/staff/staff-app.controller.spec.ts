import { describe, expect, it } from 'vitest';
import { deviceKeyHash, staffAppMinVersion } from './staff-app.controller.js';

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
