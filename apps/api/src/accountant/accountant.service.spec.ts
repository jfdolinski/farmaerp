import { describe, expect, it } from 'vitest';
import { accountantMessage, monthLabel } from './accountant.service.js';

describe('e-mail ao contador', () => {
  const mail = { company_name: 'FARMÁCIA MODELO', period: '2026-11-01', parts: 1, documents: 1 };

  it('mês no formato do contador', () => {
    expect(monthLabel('2026-11-01')).toBe('11/2026');
  });

  it('arquivo único: assunto sem parte e a quantidade de documentos', () => {
    const one = accountantMessage(mail, 1);
    expect(one.subject).toBe('XML fiscais de 11/2026 - FARMÁCIA MODELO');
    expect(one.text).toContain('referentes a 11/2026');
    expect(one.text).toContain('São 1 documento.');
    expect(accountantMessage({ ...mail, documents: 250 }, 1).text).toContain('São 250 documentos.');
  });

  it('arquivo dividido: cada e-mail diz qual parte é', () => {
    const second = accountantMessage({ ...mail, parts: 3, documents: 9000 }, 2);
    expect(second.subject).toBe('XML fiscais de 11/2026 - FARMÁCIA MODELO (parte 2 de 3)');
    expect(second.text).toContain('Esta é a parte 2 de 3');
    expect(second.text).toContain('No total são 9000 documentos.');
  });
});
