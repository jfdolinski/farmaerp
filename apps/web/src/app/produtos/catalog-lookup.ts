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

/** Resultado de app.catalog_link_open: vinculou agora ou o motivo de não vincular sozinho. */
export interface CatalogLinkResult {
  reason: string;
  code?: string;
  itemId?: string;
  productId?: string;
  productCode?: number | string;
  productName?: string;
}

/**
 * Frase do motivo para a tela do produto, ou null quando não há o que explicar (vinculou, já está
 * vinculado, pode vincular ou o código não está no Catálogo, que a tela já diz de outro jeito).
 * `product` vem só quando o item está em outro produto, para a tela mostrar o link.
 */
export function catalogLinkReasonText(result: CatalogLinkResult): { text: string; product?: { id: string; label: string } } | null {
  switch (result.reason) {
    case "no_key":
      return { text: "Não vincula sozinho: nenhuma filial da rede tem a chave do Catálogo." };
    case "unlinked":
      return { text: "Não vincula sozinho: alguém já tirou o vínculo deste produto de propósito. Se for o caso, vincule à mão." };
    case "no_barcode":
      return { text: "Não vincula sozinho: o produto não tem código de barras principal." };
    case "internal":
      return { text: "Não vincula sozinho: o código de barras principal é interno da loja e não é procurado no Catálogo." };
    case "not_ean13":
      return { text: "Não vincula sozinho: o código de barras principal não tem 13 dígitos." };
    case "several":
      return { text: "Não vincula sozinho: o código de barras principal está em mais de um item do Catálogo. Escolha o certo à mão." };
    case "pending":
      return { text: "Não vincula sozinho: o item do Catálogo com este código ainda está pendente lá. O vínculo sai quando o Catálogo liberar." };
    case "removed":
      return { text: "Não vincula sozinho: o item do Catálogo com este código saiu do Catálogo." };
    case "refused":
      return { text: "Não vinculou: o Catálogo recusou este item. Tente vincular à mão." };
    case "used":
      return result.productId
        ? {
            text: "Não vincula sozinho: este item do Catálogo já está no produto",
            product: { id: result.productId, label: [result.productCode, result.productName].filter(Boolean).join(" · ") },
          }
        : { text: "Não vincula sozinho: este item do Catálogo já está em outro produto." };
    default:
      return null;
  }
}
