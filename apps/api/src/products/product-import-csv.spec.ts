import { describe, expect, it } from 'vitest';
import { MODEL_CSV, normalizeNumber, parseProductImportCsv } from './product-import-csv.js';

describe('planilha de cadastro de produtos', () => {
  it('lê o próprio modelo', () => {
    expect(parseProductImportCsv(MODEL_CSV)).toEqual([
      { line: 2, legacy_code: '1001', barcode: '7891234567895', name: 'Dipirona 500mg 10 comprimidos', department: 'Medicamentos',
        manufacturer: 'Laboratório Exemplo', cost: '4.50', markup: '100', price: '9.00' },
      { line: 3, legacy_code: '1002', barcode: '', name: 'Sabonete neutro 90g', department: 'Higiene',
        manufacturer: 'Indústria Exemplo', cost: '2.10', markup: '60', price: '' },
    ]);
  });

  it('cabeçalho em qualquer ordem, com acento ou sem, vírgula, aspas e colunas a mais', () => {
    const csv = '﻿PRECO DE VENDA,Obs,Descrição,Código\n"R$ 1.234,56",x,"Shampoo, 200ml",A-7\n\n,,,\n';
    expect(parseProductImportCsv(csv)).toEqual([
      { line: 2, legacy_code: 'A-7', barcode: '', name: 'Shampoo, 200ml', department: '', manufacturer: '', cost: '', markup: '', price: '1234.56' },
    ]);
  });

  it('sem cabeçalho vale a ordem do modelo', () => {
    expect(parseProductImportCsv('9\t789 1234 567895\tProduto\tDepto\tFab\t1,5\t40%\t2,10\n')).toEqual([
      { line: 1, legacy_code: '9', barcode: '7891234567895', name: 'Produto', department: 'Depto', manufacturer: 'Fab', cost: '1.5', markup: '40', price: '2.10' },
    ]);
    expect(parseProductImportCsv(' \n')).toEqual([]);
  });

  it('número: o que não entende segue como veio', () => {
    expect(normalizeNumber('R$ 10,00')).toBe('10.00');
    expect(normalizeNumber('1.234')).toBe('1234');
    expect(normalizeNumber('12.5')).toBe('12.5');
    expect(normalizeNumber('abc')).toBe('abc');
  });
});
