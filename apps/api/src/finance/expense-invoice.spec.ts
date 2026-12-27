import { describe, expect, it } from 'vitest';
import { pdfText, readExpenseXml, readPaymentLine } from './expense-invoice.js';

const mod10 = (digits: string) => {
  let total = 0;
  Array.from(digits).reverse().forEach((digit, index) => {
    const product = Number(digit) * (index % 2 === 0 ? 2 : 1);
    total += product > 9 ? product - 9 : product;
  });
  return String((10 - (total % 10)) % 10);
};
const mod11 = (digits: string) => {
  const total = Array.from(digits).reverse().reduce((sum, digit, index) => sum + Number(digit) * ((index % 8) + 2), 0);
  return String(total % 11 < 2 ? 0 : 11 - (total % 11));
};
/** Linha digitável de boleto com os três dígitos certos. */
const boleto = (factor: string, cents: number) => {
  const fields = ['237933812', '6000782713', '9500006330'].map((field) => field + mod10(field));
  return `${fields[0].slice(0, 5)}.${fields[0].slice(5)} ${fields[1].slice(0, 5)}.${fields[1].slice(5)} ${fields[2].slice(0, 5)}.${fields[2].slice(5)} 9 ${factor}${String(cents).padStart(10, '0')}`;
};
/** Linha de conta de consumo: 44 algarismos em quatro blocos, cada um com o seu dígito. */
const utility = (valueKind: '6' | '7' | '8', cents: number, separator = '-') => {
  const code = `83${valueKind}0${String(cents).padStart(11, '0')}00481000180000000123456789012`;
  const check = valueKind === '8' ? mod11 : mod10;
  return [0, 11, 22, 33].map((start) => code.slice(start, start + 11)).map((block) => `${block}${separator}${check(block)}`).join(' ');
};
const REFERENCE = new Date('2026-12-05T12:00:00Z');

describe('linha digitável', () => {
  it('boleto: valor e vencimento, com o fator novo e o antigo', () => {
    // 22/02/2025 é o fator 1000 da volta; 10/12/2026 fica 656 dias depois.
    expect(readPaymentLine(`Pague até o vencimento ${boleto('1656', 61235)} obrigado`, REFERENCE)).toEqual({
      source: 'boleto', amount: '612.35', dueDate: '2026-12-10', number: null, taxes: [], barcode: boleto('1656', 61235).replace(/\D/g, '') });
    // Fator 9999 = 21/02/2025 na contagem antiga.
    expect(readPaymentLine(boleto('9999', 100), new Date('2025-02-01T00:00:00Z'))?.dueDate).toBe('2025-02-21');
    expect(readPaymentLine(boleto('0000', 5000), REFERENCE)).toMatchObject({ amount: '50.00', dueDate: null });
  });

  it('boleto: dígito errado ou valor zero não vale; os números quebrados pelo PDF valem', () => {
    const line = boleto('1656', 61235);
    expect(readPaymentLine(line.replace(/^2/, '3'), REFERENCE)).toBeNull();
    expect(readPaymentLine(boleto('1656', 0), REFERENCE)).toBeNull();
    expect(readPaymentLine(line.replace(/(\d{3})/g, '$1 '), REFERENCE)).toMatchObject({ amount: '612.35' });
    expect(readPaymentLine('sem nada 12345 aqui', REFERENCE)).toBeNull();
  });

  it('conta de consumo: só o valor, pelos dois módulos', () => {
    expect(readPaymentLine(`Luz ${utility('6', 48010)}`, REFERENCE)).toEqual({ source: 'utility', amount: '480.10', dueDate: null, number: null, taxes: [], barcode: utility('6', 48010).replace(/\D/g, '') });
    expect(readPaymentLine(utility('8', 9990, ' '), REFERENCE)).toMatchObject({ source: 'utility', amount: '99.90' });
    // Valor em quantidade de moeda (7) não é em reais.
    expect(readPaymentLine(utility('7', 48010), REFERENCE)).toBeNull();
    expect(readPaymentLine(utility('6', 48010).replace(/-\d /, '-x '), REFERENCE)).toBeNull();
  });
});

describe('XML da nota', () => {
  it('NF-e: total, primeira duplicata e impostos', () => {
    const xml = `<?xml version="1.0"?><nfeProc xmlns="http://www.portalfiscal.inf.br/nfe"><NFe><infNFe>
      <ide><nNF>4521</nNF></ide>
      <total><ICMSTot><vBC>1000.00</vBC><vICMS>180.00</vICMS><vPIS>16.50</vPIS><vCOFINS>76.00</vCOFINS><vNF>1000.00</vNF></ICMSTot>
        <retTrib><vRetPIS>1.00</vRetPIS><vRetCOFINS>2.00</vRetCOFINS><vRetCSLL>3.00</vRetCSLL><vIRRF>15.00</vIRRF></retTrib>
        <IBSCBSTot><vBCIBSCBS>1000.00</vBCIBSCBS><gIBS><vIBS>1.00</vIBS></gIBS><gCBS><vCBS>9.00</vCBS></gCBS></IBSCBSTot></total>
      <cobr><dup><nDup>001</nDup><dVenc>2026-12-20</dVenc><vDup>500.00</vDup></dup><dup><nDup>002</nDup><dVenc>2027-01-20</dVenc><vDup>500.00</vDup></dup></cobr>
    </infNFe></NFe></nfeProc>`;
    expect(readExpenseXml(xml)).toEqual({
      source: 'xml', amount: '1000.00', dueDate: '2026-12-20', number: '4521',
      taxes: [
        { kind: 'icms', amount: '180.00', base: '1000.00', rate: null }, { kind: 'pis', amount: '16.50', base: null, rate: null },
        { kind: 'cofins', amount: '76.00', base: null, rate: null }, { kind: 'ibs', amount: '1.00', base: '1000.00', rate: null },
        { kind: 'cbs', amount: '9.00', base: '1000.00', rate: null }, { kind: 'irrf', amount: '15.00', base: null, rate: null },
        { kind: 'csrf', amount: '6.00', base: null, rate: null },
      ],
    });
  });

  it('energia (NF3e) e comunicação (NFCom): total e vencimento da fatura', () => {
    const energy = `<nf3eProc><NF3e><infNF3e><ide><nNF>778</nNF></ide>
      <total><ICMSTot><vBC>612.35</vBC><vICMS>110.22</vICMS></ICMSTot><vPIS>6.10</vPIS><vCOFINS>28.11</vCOFINS><vNF>612.35</vNF></total>
      <gFat><dVencFat>2026-12-15</dVencFat></gFat></infNF3e></NF3e></nf3eProc>`;
    expect(readExpenseXml(energy)).toMatchObject({ amount: '612.35', dueDate: '2026-12-15', number: '778',
      taxes: [{ kind: 'icms', amount: '110.22', base: '612.35' }, { kind: 'pis', amount: '6.10' }, { kind: 'cofins', amount: '28.11' }] });
    const phone = `<NFCom><infNFCom><ide><nNF>31</nNF></ide><total><vNF>199.90</vNF><ICMSTot><vBC>0.00</vBC><vICMS>0.00</vICMS></ICMSTot></total>
      <gFat><dVencFat>2026-12-08</dVencFat></gFat></infNFCom></NFCom>`;
    expect(readExpenseXml(phone)).toEqual({ source: 'xml', amount: '199.90', dueDate: '2026-12-08', number: '31', taxes: [] });
  });

  it('CT-e e NFS-e nacional', () => {
    const cte = `<cteProc><CTe><infCte><ide><nCT>90</nCT></ide><vPrest><vTPrest>350.00</vTPrest></vPrest>
      <imp><ICMS><ICMS00><CST>00</CST><vBC>350.00</vBC><pICMS>12.00</pICMS><vICMS>42.00</vICMS></ICMS00></ICMS></imp></infCte></CTe></cteProc>`;
    expect(readExpenseXml(cte)).toEqual({ source: 'xml', amount: '350.00', dueDate: null, number: '90',
      taxes: [{ kind: 'icms', amount: '42.00', base: '350.00', rate: '12.0000' }] });
    const nfse = (retention: string) => `<NFSe><infNFSe><nNFSe>15</nNFSe><valores><vBC>2000.00</vBC><pAliqAplic>5.00</pAliqAplic><vISSQN>100.00</vISSQN><vLiq>1870.00</vLiq></valores>
      <DPS><infDPS><valores><vServPrest><vServ>2000.00</vServ></vServPrest><trib><tribMun><tpRetISSQN>${retention}</tpRetISSQN></tribMun>
      <tribFed><vRetIRRF>30.00</vRetIRRF></tribFed></trib></valores></infDPS></DPS></infNFSe></NFSe>`;
    expect(readExpenseXml(nfse('2'))).toEqual({ source: 'xml', amount: '1870.00', dueDate: null, number: '15',
      taxes: [{ kind: 'iss', amount: '100.00', base: '2000.00', rate: '5.0000' }, { kind: 'irrf', amount: '30.00', base: null, rate: null }] });
    expect(readExpenseXml(nfse('1'))?.taxes).toEqual([{ kind: 'irrf', amount: '30.00', base: null, rate: null }]);
  });

  it('o que não é nota, não tem valor ou está quebrado vale nada', () => {
    expect(readExpenseXml('<pedido><total>10.00</total></pedido>')).toBeNull();
    expect(readExpenseXml('<NFe><infNFe><total><ICMSTot><vNF>0.00</vNF></ICMSTot></total></infNFe></NFe>')).toBeNull();
    expect(readExpenseXml('<NFe><infNFe><total><ICMSTot><vNF>dez</vNF></ICMSTot></total></infNFe></NFe>')).toBeNull();
    expect(readExpenseXml('isto não é xml <<<')).toBeNull();
  });
});

describe('texto do PDF', () => {
  /** Um PDF mínimo com uma linha de texto. */
  const pdfWith = (line: string) => {
    const stream = `BT /F1 12 Tf 50 700 Td (${line}) Tj ET`;
    const objects = [
      '<< /Type /Catalog /Pages 2 0 R >>', '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
      `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`, '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    ];
    let pdf = '%PDF-1.4\n';
    const offsets = objects.map((object, index) => {
      const offset = pdf.length;
      pdf += `${index + 1} 0 obj\n${object}\nendobj\n`;
      return offset;
    });
    const xref = pdf.length;
    pdf += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n${offsets.map((offset) => `${String(offset).padStart(10, '0')} 00000 n \n`).join('')}`;
    pdf += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF`;
    return Buffer.from(pdf, 'latin1');
  };

  it('acha a linha digitável dentro do PDF; arquivo torto vale nada', async () => {
    const content = await pdfText(pdfWith(`Linha digitavel: ${boleto('1656', 61235)}`));
    expect(readPaymentLine(content ?? '', REFERENCE)).toMatchObject({ source: 'boleto', amount: '612.35', dueDate: '2026-12-10' });
    expect(await pdfText(Buffer.from('isto não é um pdf'))).toBeNull();
  });
});
