const NAMED: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };

/**
 * Texto de XML como foi escrito: "F&amp;F" volta a ser "F&F". Troca só as cinco entidades do XML e os
 * códigos de caractere, uma vez cada (o que não existe fica como veio).
 */
export function decodeXmlText(value: string): string {
  if (!value.includes('&')) return value;
  return value.replace(/&(?:(amp|lt|gt|quot|apos)|#x([0-9a-f]{1,6})|#([0-9]{1,7}));/gi, (entity, name?: string, hex?: string, decimal?: string) => {
    if (name) return NAMED[name.toLowerCase()];
    const code = hex ? parseInt(hex, 16) : Number(decimal);
    const valid = code === 9 || code === 10 || code === 13 || (code >= 32 && code <= 0x10ffff && (code < 0xd800 || code > 0xdfff));
    return valid ? String.fromCodePoint(code) : entity;
  });
}

/**
 * Para o XMLParser. As entidades do próprio parser ficam desligadas (proteção contra expansão de
 * texto); o texto de cada campo é trocado aqui, sem definições vindas do arquivo.
 */
export const XML_TEXT_OPTIONS = {
  processEntities: false,
  htmlEntities: false,
  tagValueProcessor: (_name: string, value: unknown) => (typeof value === 'string' ? decodeXmlText(value) : value),
};
