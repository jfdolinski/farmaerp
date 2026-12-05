import { describe, expect, it } from 'vitest';
import { normalizeDate, PROMOTION_MODEL_CSV, readPromotionImportCsv } from './promotion-import-csv.js';

describe('planilha de promoções', () => {
  it('lê o próprio modelo', () => {
    expect(readPromotionImportCsv(PROMOTION_MODEL_CSV)).toEqual({
      header: true,
      rows: [{ line: 2, barcode: '7891234567895', name: 'Dipirona 500mg 10 comprimidos', price: '7.90', start: '2026-12-01', end: '2026-12-31' }],
    });
  });

  it('títulos escritos de outro jeito e em outra ordem, vírgula, aspas e colunas a mais', () => {
    const csv = '﻿Data final,Obs,"Valor da promoção",Código de barras,Nome do produto,Data de início\n' +
      '31/1/2027,x,"R$ 1.234,56",789 1234 567895,"Fralda, tamanho G",5/12/2026\n\n,,,,,\n';
    expect(readPromotionImportCsv(csv).rows).toEqual([
      { line: 2, barcode: '7891234567895', name: 'Fralda, tamanho G', price: '1234.56', start: '2026-12-05', end: '2027-01-31' },
    ]);
  });

  it('sem cabeçalho vale a ordem do modelo', () => {
    expect(readPromotionImportCsv('7891234567895;Dipirona;7,9;01/12/2026;31/12/2026\n')).toEqual({
      header: false,
      rows: [{ line: 1, barcode: '7891234567895', name: 'Dipirona', price: '7.9', start: '2026-12-01', end: '2026-12-31' }],
    });
  });

  it('datas: dd/mm/aaaa com ou sem hora, aaaa-mm-dd; o resto segue como veio para o banco recusar', () => {
    expect(normalizeDate('15/12/2026')).toBe('2026-12-15');
    expect(normalizeDate('1/2/2027 00:00:00')).toBe('2027-02-01');
    expect(normalizeDate('15.12.2026')).toBe('2026-12-15');
    expect(normalizeDate('2026-12-15')).toBe('2026-12-15');
    expect(normalizeDate('15/12/26')).toBe('15/12/26');
    expect(normalizeDate('amanhã')).toBe('amanhã');
  });
});
