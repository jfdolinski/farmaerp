// Tipos do produto, usados no cadastro, na lista e na entrada de mercadoria.
export type ProductKind = "resale" | "internal_use" | "gift" | "fixed_asset" | "service";

/** Tipos do produto, com o efeito de cada um. */
export const PRODUCT_KINDS: { value: ProductKind; label: string; hint: string }[] = [
  { value: "resale", label: "Produto para revenda", hint: "Entra pela nota, soma estoque e é vendido no caixa." },
  { value: "internal_use", label: "Consumo interno", hint: "Entra pela nota com custo e contas a pagar, sem estoque. Não é vendido." },
  { value: "gift", label: "Brinde", hint: "Entra pela nota com custo e contas a pagar, sem estoque. Não é vendido." },
  { value: "fixed_asset", label: "Imobilizado", hint: "Entra pela nota e soma estoque. Não é vendido." },
  { value: "service", label: "Serviço", hint: "Não controla estoque nem entra por nota de compra. É vendido no caixa." },
];
export const kindLabel = (kind: string | null | undefined) => PRODUCT_KINDS.find((k) => k.value === kind)?.label ?? "Produto para revenda";
