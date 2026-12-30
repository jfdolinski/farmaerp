import { XMLParser } from 'fast-xml-parser';
import { XML_TEXT_OPTIONS } from '../common/xml-text.js';

/**
 * Leitura das faturas de despesa que chegam por e-mail: o XML da nota (NF-e, NFS-e nacional, CT-e,
 * NF3e de energia e NFCom de comunicação) e a linha digitável achada no texto de um PDF. Nada aqui
 * confere assinatura: o que sai daqui só muda despesa sem baixa, e tudo fica registrado.
 */

export type InvoiceTaxKind = 'pis' | 'cofins' | 'icms' | 'ibs' | 'cbs' | 'iss' | 'irrf' | 'inss' | 'csrf';

export interface InvoiceTax {
  kind: InvoiceTaxKind;
  base: string | null;
  rate: string | null;
  amount: string;
}

export interface ReadInvoice {
  source: 'xml' | 'boleto' | 'utility';
  /** Valor a pagar, com duas casas. */
  amount: string;
  /** Vencimento (AAAA-MM-DD), quando o documento traz. */
  dueDate: string | null;
  number: string | null;
  taxes: InvoiceTax[];
  /** Os números da linha digitável, quando ela foi lida; o banco confere os dígitos. */
  barcode?: string;
}

type Node = Record<string, unknown>;

const parser = new XMLParser({ ignoreAttributes: true, removeNSPrefix: true, parseTagValue: false, ...XML_TEXT_OPTIONS });

const first = (value: unknown): unknown => (Array.isArray(value) ? value[0] : value);
const node = (value: unknown): Node | null => {
  const one = first(value);
  return one !== null && typeof one === 'object' ? (one as Node) : null;
};
/** Desce pelos nomes; em lista, fica com o primeiro. */
const at = (root: unknown, ...path: string[]): unknown => path.reduce<unknown>((current, key) => node(current)?.[key], root);
const text = (value: unknown): string | null => {
  const one = first(value);
  return typeof one === 'string' && one.trim() !== '' ? one.trim() : null;
};
/** Valor em reais com até duas casas (o XML fiscal usa ponto). Zero, negativo ou torto vale null. */
const money = (value: unknown): string | null => {
  const raw = text(value);
  if (!raw || !/^\d{1,13}(\.\d{1,2})?$/.test(raw)) return null;
  const amount = Number(raw);
  return amount > 0 ? amount.toFixed(2) : null;
};
const rate = (value: unknown): string | null => {
  const raw = text(value);
  if (!raw || !/^\d{1,3}(\.\d{1,4})?$/.test(raw)) return null;
  return Number(raw) <= 100 ? Number(raw).toFixed(4) : null;
};
const date = (value: unknown): string | null => {
  const raw = text(value)?.slice(0, 10);
  return raw && /^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$/.test(raw) ? raw : null;
};
const sum = (...values: (string | null)[]): string | null => {
  const total = values.reduce((acc, value) => acc + Math.round(Number(value ?? 0) * 100), 0);
  return total > 0 ? (total / 100).toFixed(2) : null;
};

function taxes(found: [InvoiceTaxKind, string | null, string | null, string | null][]): InvoiceTax[] {
  return found.flatMap(([kind, amount, base, taxRate]) => (amount ? [{ kind, amount, base, rate: taxRate }] : []));
}

/** IBS e CBS do grupo de totais da reforma tributária (IBSCBSTot), igual nos documentos novos. */
function reformTaxes(total: unknown): [InvoiceTaxKind, string | null, string | null, string | null][] {
  const group = at(total, 'IBSCBSTot');
  const base = money(at(group, 'vBCIBSCBS'));
  return [
    ['ibs', money(at(group, 'gIBS', 'vIBS')), base, null],
    ['cbs', money(at(group, 'gCBS', 'vCBS')), base, null],
  ];
}

function readNfe(inf: unknown): ReadInvoice | null {
  const total = at(inf, 'total');
  const icms = at(total, 'ICMSTot');
  const amount = money(at(icms, 'vNF'));
  if (!amount) return null;
  const retained = at(total, 'retTrib');
  return {
    source: 'xml',
    amount,
    dueDate: date(at(inf, 'cobr', 'dup', 'dVenc')),
    number: text(at(inf, 'ide', 'nNF')),
    taxes: taxes([
      ['icms', money(at(icms, 'vICMS')), money(at(icms, 'vBC')), null],
      ['pis', money(at(icms, 'vPIS')), null, null],
      ['cofins', money(at(icms, 'vCOFINS')), null, null],
      ...reformTaxes(total),
      ['iss', money(at(total, 'ISSQNtot', 'vISSRet')), null, null],
      ['irrf', money(at(retained, 'vIRRF')), money(at(retained, 'vBCIRRF')), null],
      ['inss', money(at(retained, 'vRetPrev')), money(at(retained, 'vBCRetPrev')), null],
      ['csrf', sum(money(at(retained, 'vRetPIS')), money(at(retained, 'vRetCOFINS')), money(at(retained, 'vRetCSLL'))), null, null],
    ]),
  };
}

/** NF3e (energia) e NFCom (comunicação): os totais e a fatura têm o mesmo desenho. */
function readUtilityNote(inf: unknown): ReadInvoice | null {
  const total = at(inf, 'total');
  const icms = at(total, 'ICMSTot');
  const amount = money(at(total, 'vNF'));
  if (!amount) return null;
  const retained = at(total, 'vRetTribTot');
  return {
    source: 'xml',
    amount,
    dueDate: date(at(inf, 'gFat', 'dVencFat')),
    number: text(at(inf, 'ide', 'nNF')),
    taxes: taxes([
      ['icms', money(at(icms, 'vICMS')), money(at(icms, 'vBC')), null],
      ['pis', money(at(total, 'vPIS')), null, null],
      ['cofins', money(at(total, 'vCOFINS')), null, null],
      ...reformTaxes(total),
      ['irrf', money(at(retained, 'vIRRF')), null, null],
      ['csrf', sum(money(at(retained, 'vRetPIS')), money(at(retained, 'vRetCofins')), money(at(retained, 'vRetCSLL'))), null, null],
    ]),
  };
}

function readCte(inf: unknown): ReadInvoice | null {
  const amount = money(at(inf, 'vPrest', 'vTPrest'));
  if (!amount) return null;
  // O ICMS do CT-e vem num grupo por situação (ICMS00, ICMS20...): vale o que tiver valor.
  const groups = Object.values(node(at(inf, 'imp', 'ICMS')) ?? {});
  const icms = groups.find((group) => money(at(group, 'vICMS')));
  return {
    source: 'xml',
    amount,
    dueDate: null,
    number: text(at(inf, 'ide', 'nCT')),
    taxes: taxes([
      ['icms', money(at(icms, 'vICMS')), money(at(icms, 'vBC')), rate(at(icms, 'pICMS'))],
      ...reformTaxes(at(inf, 'imp')),
    ]),
  };
}

/** NFS-e do padrão nacional: o valor a pagar é o líquido; ISS só entra quando retido pelo tomador. */
function readNfse(inf: unknown): ReadInvoice | null {
  const values = at(inf, 'valores');
  const dps = at(inf, 'DPS', 'infDPS');
  const amount = money(at(values, 'vLiq')) ?? money(at(dps, 'valores', 'vServPrest', 'vServ'));
  if (!amount) return null;
  const tributes = at(dps, 'valores', 'trib');
  const federal = at(tributes, 'tribFed');
  const issRetained = text(at(tributes, 'tribMun', 'tpRetISSQN')) === '2';
  return {
    source: 'xml',
    amount,
    dueDate: null,
    number: text(at(inf, 'nNFSe')),
    taxes: taxes([
      ['pis', money(at(federal, 'piscofins', 'vPis')), money(at(federal, 'piscofins', 'vBCPisCofins')), rate(at(federal, 'piscofins', 'pAliqPis'))],
      ['cofins', money(at(federal, 'piscofins', 'vCofins')), money(at(federal, 'piscofins', 'vBCPisCofins')), rate(at(federal, 'piscofins', 'pAliqCofins'))],
      ['iss', issRetained ? money(at(values, 'vISSQN')) : null, money(at(values, 'vBC')), rate(at(values, 'pAliqAplic'))],
      ['irrf', money(at(federal, 'vRetIRRF')), null, null],
      ['inss', money(at(federal, 'vRetCP')), null, null],
      ['csrf', money(at(federal, 'vRetCSLL')), null, null],
    ]),
  };
}

/** O que dá para ler do XML de uma nota; null quando não é um documento conhecido ou não tem valor. */
export function readExpenseXml(xml: string): ReadInvoice | null {
  let doc: unknown;
  try {
    doc = parser.parse(xml);
  } catch {
    return null;
  }
  const pick = (proc: string, root: string, inf: string) => at(doc, proc, root, inf) ?? at(doc, root, inf);
  const nfe = pick('nfeProc', 'NFe', 'infNFe');
  if (nfe) return readNfe(nfe);
  const energy = pick('nf3eProc', 'NF3e', 'infNF3e');
  if (energy) return readUtilityNote(energy);
  const communication = pick('nfcomProc', 'NFCom', 'infNFCom');
  if (communication) return readUtilityNote(communication);
  const cte = pick('cteProc', 'CTe', 'infCte');
  if (cte) return readCte(cte);
  const nfse = at(doc, 'NFSe', 'infNFSe');
  if (nfse) return readNfse(nfse);
  return null;
}

/** Dígito do módulo 10 (pesos 2 e 1 da direita para a esquerda, somando os algarismos). */
function mod10(digits: string): number {
  let total = 0;
  let weight = 2;
  for (let i = digits.length - 1; i >= 0; i -= 1) {
    const product = Number(digits[i]) * weight;
    total += product > 9 ? product - 9 : product;
    weight = weight === 2 ? 1 : 2;
  }
  return (10 - (total % 10)) % 10;
}

/** Dígito do módulo 11 das contas de consumo (pesos de 2 a 9; resto 0 ou 1 dá zero). */
function mod11(digits: string): number {
  let total = 0;
  let weight = 2;
  for (let i = digits.length - 1; i >= 0; i -= 1) {
    total += Number(digits[i]) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const rest = total % 11;
  return rest < 2 ? 0 : 11 - rest;
}

const DAY_MS = 86_400_000;
const isoDay = (time: number) => new Date(time).toISOString().slice(0, 10);

/**
 * Vencimento do boleto pelo fator (dias desde 07/10/1997). O fator voltou a 1000 em 22/02/2025:
 * entre as duas leituras possíveis, vale a mais perto da data de referência.
 */
function boletoDueDate(factor: number, reference: Date): string | null {
  if (factor === 0) return null;
  const oldRound = Date.UTC(1997, 9, 7) + factor * DAY_MS;
  if (factor < 1000) return isoDay(oldRound);
  const newRound = Date.UTC(2025, 1, 22) + (factor - 1000) * DAY_MS;
  return isoDay(Math.abs(newRound - reference.getTime()) <= Math.abs(oldRound - reference.getTime()) ? newRound : oldRound);
}

const BOLETO = /(\d{5})[.\s]?(\d{5})\s*(\d{5})[.\s]?(\d{6})\s*(\d{5})[.\s]?(\d{6})\s*(\d)\s*(\d{14})(?!\d)/g;
const UTILITY = /(8\d{10})[\s.-]*(\d)\s*(\d{11})[\s.-]*(\d)\s*(\d{11})[\s.-]*(\d)\s*(\d{11})[\s.-]*(\d)(?!\d)/g;

function boletoIn(content: string, reference: Date): ReadInvoice | null {
  for (const match of content.matchAll(BOLETO)) {
    const [, a1, a2, b1, b2, c1, c2, , tail] = match;
    const fields = [a1 + a2, b1 + b2, c1 + c2];
    if (!fields.every((field) => mod10(field.slice(0, -1)) === Number(field.at(-1)))) continue;
    const cents = Number(tail.slice(4));
    if (cents === 0) continue;
    return {
      source: 'boleto', amount: (cents / 100).toFixed(2), dueDate: boletoDueDate(Number(tail.slice(0, 4)), reference), number: null, taxes: [],
      barcode: match.slice(1).join(''),
    };
  }
  return null;
}

function utilityIn(content: string): ReadInvoice | null {
  for (const match of content.matchAll(UTILITY)) {
    const blocks = [[match[1], match[2]], [match[3], match[4]], [match[5], match[6]], [match[7], match[8]]];
    const code = blocks.map(([block]) => block).join('');
    // Terceiro algarismo: 6 e 7 conferem pelo módulo 10; 8 e 9, pelo 11. Só 6 e 8 trazem o valor em reais.
    const check = code[2] === '6' || code[2] === '7' ? mod10 : code[2] === '8' || code[2] === '9' ? mod11 : null;
    if (!check || !blocks.every(([block, digit]) => check(block) === Number(digit))) continue;
    if (code[2] !== '6' && code[2] !== '8') continue;
    const cents = Number(code.slice(4, 15));
    if (cents === 0) continue;
    return { source: 'utility', amount: (cents / 100).toFixed(2), dueDate: null, number: null, taxes: [], barcode: match.slice(1).join('') };
  }
  return null;
}

/**
 * A linha digitável no texto de um PDF: boleto (valor e vencimento) ou conta de consumo (só o
 * valor). Tenta o texto como veio e depois sem os espaços, porque o PDF pode quebrar os números.
 */
export function readPaymentLine(content: string, reference: Date): ReadInvoice | null {
  const compact = content.replace(/\s+/g, '');
  return boletoIn(content, reference) ?? utilityIn(content) ?? boletoIn(compact, reference) ?? utilityIn(compact);
}

const MAX_PDF_PAGES = 5;

/** O texto das primeiras páginas de um PDF; null quando não abre (protegido, torto ou só imagem). */
export async function pdfText(content: Buffer): Promise<string | null> {
  try {
    const { getDocument } = await import('pdfjs-dist/legacy/build/pdf.mjs');
    const document = await getDocument({
      data: new Uint8Array(content), isEvalSupported: false, useSystemFonts: false, disableFontFace: true, verbosity: 0,
    }).promise;
    try {
      const pages: string[] = [];
      for (let number = 1; number <= Math.min(document.numPages, MAX_PDF_PAGES); number += 1) {
        const page = await document.getPage(number);
        const items = (await page.getTextContent()).items as { str?: string }[];
        pages.push(items.map((item) => item.str ?? '').join(' '));
      }
      const all = pages.join('\n').trim();
      return all === '' ? null : all;
    } finally {
      await document.destroy();
    }
  } catch {
    return null;
  }
}
