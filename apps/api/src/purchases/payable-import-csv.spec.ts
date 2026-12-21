import { describe, expect, it } from 'vitest';
import { PayableImportFormatError, readPayableImportCsv } from './payable-import-csv.js';

const TITLES = 'cnpj_fornecedor;nome_fornecedor;numero_documento;vencimento;valor;desconto;acrescimo;taxa_boleto';

describe('arquivo de contas a pagar', () => {
  it('lê as linhas com o formato brasileiro e pula as vazias', () => {
    const rows = readPayableImportCsv(
      `\uFEFF${TITLES}\r\n11.222.333/0001-81;Distribuidora Fictícia Ltda;BOL-1;25/01/2027;1.234,56;10,00;;3,5\r\n;;;;;;;\r\n11222333000181;Distribuidora;2;2027-02-25;R$ 90,00\r\n`,
    );
    expect(rows).toEqual([
      { line: 2, cnpj: '11.222.333/0001-81', name: 'Distribuidora Fictícia Ltda', number: 'BOL-1', due_date: '2027-01-25', amount: '1234.56', discount: '10.00', surcharge: null, bank_fee: '3.5' },
      { line: 4, cnpj: '11222333000181', name: 'Distribuidora', number: '2', due_date: '2027-02-25', amount: '90.00', discount: null, surcharge: null, bank_fee: null },
    ]);
  });

  it('colunas em outra ordem, a mais e sem as opcionais', () => {
    const rows = readPayableImportCsv('Valor;extra;VENCIMENTO;numero_documento;nome_fornecedor;cnpj_fornecedor\n50;x;01/03/2027;9;Fornecedor;11222333000181');
    expect(rows).toEqual([
      { line: 2, cnpj: '11222333000181', name: 'Fornecedor', number: '9', due_date: '2027-03-01', amount: '50', discount: null, surcharge: null, bank_fee: null },
    ]);
  });

  it('célula que não dá para ler segue para o banco recusar só a linha', () => {
    const [row] = readPayableImportCsv(`${TITLES}\n11222333000181;Fornecedor;1;31/02/2027;dez reais;1,234;-5;`);
    expect(row).toMatchObject({ due_date: null, amount: '?', discount: '?', surcharge: '?', bank_fee: null });
  });

  it('sem uma coluna obrigatória, recusa o arquivo', () => {
    expect(() => readPayableImportCsv('cnpj_fornecedor;nome_fornecedor;vencimento;valor\n')).toThrow(PayableImportFormatError);
    expect(() => readPayableImportCsv('')).toThrow(PayableImportFormatError);
  });
});
