import { describe, expect, it } from 'vitest';
import { staffAppMinVersion } from './staff-app.controller.js';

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
