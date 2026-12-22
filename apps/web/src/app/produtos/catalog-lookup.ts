/** Código de barras que a tela do produto consulta no Catálogo para sugerir o vínculo. */
export interface LookupBarcode {
  code: string;
  is_internal: boolean;
  is_primary: boolean;
}

/**
 * Só o código de barras principal, e só se não for interno da loja: os outros códigos nem são
 * consultados (a consulta de um código desconhecido cria um cadastro pendente no Catálogo).
 */
export function catalogLookupCodes(barcodes: LookupBarcode[]): string[] {
  const primary = barcodes.find((row) => row.is_primary && !row.is_internal);
  return primary ? [primary.code] : [];
}
