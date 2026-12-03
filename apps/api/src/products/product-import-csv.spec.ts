import { describe, expect, it } from 'vitest';
import { MODEL_CSV, normalizeNumber, parseProductImportCsv, readProductImportCsv } from './product-import-csv.js';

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

  it('planilha exportada de outro sistema: títulos com acentuação quebrada, \\N e markup negativo', () => {
    const csv =
      'c\uFFFDdigo anterior; c\uFFFDdigo de barras; descri\uFFFD\uFFFDo; departamento; fabricante; pre\uFFFDo de custo; margem (markup %) e pre\uFFFDo de venda;Pre\u00C3\u00A7o de venda\r\n' +
      '14075;4005808713448;DES NIVEA ROLL ON DRY 50 ML;PERFUMARIA;\\N;7,58;68,47;12,77\r\n' +
      '99;\\N;"TORLOS H 50 + 12;5MG";ETICOS;NULL;89,3;-26,32;65,8\r\n';
    expect(readProductImportCsv(csv)).toEqual({
      header: true,
      rows: [
        { line: 2, legacy_code: '14075', barcode: '4005808713448', name: 'DES NIVEA ROLL ON DRY 50 ML', department: 'PERFUMARIA',
          manufacturer: '', cost: '7.58', markup: '68.47', price: '12.77' },
        { line: 3, legacy_code: '99', barcode: '', name: 'TORLOS H 50 + 12;5MG', department: 'ETICOS', manufacturer: '',
          cost: '89.3', markup: '-26.32', price: '65.8' },
      ],
    });
    expect(readProductImportCsv('1;;Produto um;;;;;2,00\n').header).toBe(false);
  });
});
