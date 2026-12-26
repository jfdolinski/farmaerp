import type { PriceItem } from "./prices";

type FamilyProduct = NonNullable<PriceItem["family"]>["products"][number];

/** A linha como a API manda: a família só identificada; os produtos dela vêm uma vez em `families`. */
export type PriceItemData = Omit<PriceItem, "family"> & { family: null | { id: string; name: string; key: string } };
/** Produtos de cada família (chave "família:filial"), com o da própria linha junto. */
export type PriceFamilies = Record<string, FamilyProduct[]>;

/** Põe em cada linha os outros produtos da família dela. */
export function withFamilies(items: PriceItemData[], families: PriceFamilies | undefined): PriceItem[] {
  return items.map((item) => ({
    ...item,
    family: item.family && {
      ...item.family,
      products: (families?.[item.family.key] ?? []).filter((product) => product.product_id !== item.product_id),
    },
  }));
}

/**
 * As famílias de uma lista de linhas, cada uma uma vez, com os produtos relacionados que não estão
 * na própria lista. Linha a linha, 300 itens da mesma família davam 90 mil linhas na tela.
 */
export function relatedFamilies(items: PriceItem[]) {
  const listed = new Set(items.map((item) => item.product_id));
  const groups = new Map<string, { key: string; name: string; items: PriceItem[]; products: FamilyProduct[] }>();
  for (const item of items) {
    if (!item.family) continue;
    let group = groups.get(item.family.key);
    if (!group) {
      // Os relacionados são os mesmos para todas as linhas da família (menos a própria): basta a primeira.
      group = { key: item.family.key, name: item.family.name, items: [], products: item.family.products.filter((product) => !listed.has(product.product_id)) };
      groups.set(item.family.key, group);
    }
    group.items.push(item);
  }
  return [...groups.values()];
}
