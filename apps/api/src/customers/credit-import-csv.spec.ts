import { describe, expect, it } from 'vitest';
import { CreditImportFormatError, readCreditImportCsv } from './credit-import-csv.js';

const HEADER =
  'cnpj_filial;clientes_id;nome;cpf;data_nasc;data_emissao;codigo_produto;quantidade_produto;valor_unitario;valor_total;numero_nota_fiscal;data_vencimento;;;;';

describe('arquivo do crediário', () => {
  it('lê as linhas do sistema anterior, com número e data no formato brasileiro', () => {
    const rows = readCreditImportCsv(
      `﻿${HEADER}\r\n` +
        '11222333000181;687;CLIENTE TESTE;5298224725;1899-12-30;25/01/2023 00:00;28567;1;13,5;13,5;7918;01/02/2023;;;;\r\n' +
        ';;;;;;;;;;;;;;;\r\n' +
        '11222333000181;12;OUTRO CLIENTE;;1980-05-04;26/01/2023 14:30;1.001;2;1.234,56;2.469,12;7924;01/02/2023;;;;\r\n',
    );
    expect(rows).toEqual([
      {
        line: 2, branch_cnpj: '11222333000181', customer_code: '687', name: 'CLIENTE TESTE', document: '5298224725',
        birth_date: null, issued_at: '2023-01-25T00:00:00-03:00', product_code: '28567', quantity: '1', unit_price: '13.5',
        total: '13.5', note: '7918', due_date: '2023-02-01',
      },
      {
        line: 4, branch_cnpj: '11222333000181', customer_code: '12', name: 'OUTRO CLIENTE', document: '',
        birth_date: '1980-05-04', issued_at: '2023-01-26T14:30:00-03:00', product_code: '1.001', quantity: '2',
        unit_price: '1234.56', total: '2469.12', note: '7924', due_date: '2023-02-01',
      },
    ]);
  });

  it('aponta a linha e a coluna do que não deu para ler', () => {
    const read = (line: string) => () => readCreditImportCsv(`${HEADER}\n${line}`);
    expect(read('1;2;N;;;31/02/2023;9;1;1;1;5;01/03/2023')).toThrow(new CreditImportFormatError(2, 'data_emissao'));
    expect(read('1;2;N;;;01/02/2023;9;um;1;1;5;01/03/2023')).toThrow(new CreditImportFormatError(2, 'quantidade_produto'));
    expect(read('1;2;N;;;01/02/2023;9;1;1;1;;01/03/2023')).toThrow(new CreditImportFormatError(2, 'numero_nota_fiscal'));
    expect(() => readCreditImportCsv('nome;cpf\nA;1')).toThrow(new CreditImportFormatError(1, 'cnpj_filial'));
  });
});
