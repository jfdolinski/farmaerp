// Contas da tela de sugestão de compra, separadas para poderem ser testadas.
// A sugestão vem do banco; aqui ficam o ajuste manual, os totais, a conta por extenso e a planilha.

function decimal(value: number, digits = 3): string {
  return value.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

export const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

export interface SuggestionProduct {
  id: string;
  code: number;
  name: string;
  barcode: string | null;
  curve: string | null;
  supplierId: string | null;
  supplierName: string | null;
  supplierCode: string | null;
  stock: number;
  incoming: number;
  /** Parte do a caminho que é saldo de pedido de compra enviado. */
  ordered: number;
  /** Quanto do produto já está em rascunho de pedido (não conta como a caminho). */
  drafted: number;
  minimum: number;
  maximum: number;
  locked: boolean;
  needed: number;
  pack: number;
  packs: number;
  suggested: number;
  lastCost: number | null;
  lastPurchaseAt: string | null;
  total: number | null;
  surplus: { branchId: string; branchName: string; quantity: number }[];
}

export interface Suggestion {
  total: number;
  withoutSupplier: number;
  estimatedTotal: number;
  suppliers: { id: string; name: string; products: number; total: number }[];
  listed: number;
  listedTotal: number;
  products: SuggestionProduct[];
}

/** O que a pessoa mudou na conferência: quantidade digitada por produto ("" = a sugerida) e os tirados da lista. */
export interface Adjustments {
  quantities: Record<string, string>;
  removed: Record<string, boolean>;
}

/** A quantidade que vale para o produto: a digitada, se for um número válido; senão a sugerida. */
export function quantityOf(product: SuggestionProduct, adjustments: Adjustments): number {
  const typed = adjustments.quantities[product.id]?.trim().replace(",", ".");
  if (typed === undefined || typed === "") return product.suggested;
  const value = Number(typed);
  return /^\d{1,7}(\.\d{1,3})?$/.test(typed) ? value : product.suggested;
}

/** A quantidade digitada não serve: devolve o aviso; serve ou está vazia: null. */
export function quantityProblem(typed: string | undefined): string | null {
  const text = typed?.trim().replace(",", ".") ?? "";
  if (text === "" || /^\d{1,7}(\.\d{1,3})?$/.test(text)) return null;
  return "Informe a quantidade em unidades, com até três casas.";
}

export interface SupplierGroup {
  key: string;
  supplierId: string | null;
  name: string;
  products: SuggestionProduct[];
  units: number;
  total: number;
  withoutCost: number;
}

/** Os produtos que continuam na lista, por fornecedor ("Sem fornecedor" no fim), com os totais já ajustados. */
export function groupBySupplier(products: SuggestionProduct[], adjustments: Adjustments): SupplierGroup[] {
  const groups = new Map<string, SupplierGroup>();
  for (const product of products) {
    if (adjustments.removed[product.id]) continue;
    const quantity = quantityOf(product, adjustments);
    if (quantity <= 0) continue;
    const key = product.supplierId ?? "none";
    const group = groups.get(key) ?? { key, supplierId: product.supplierId, name: product.supplierName ?? "Sem fornecedor", products: [], units: 0, total: 0, withoutCost: 0 };
    group.products.push(product);
    group.units += quantity;
    if (product.lastCost === null) group.withoutCost += 1;
    else group.total += Math.round(quantity * product.lastCost * 100) / 100;
    groups.set(key, group);
  }
  return [...groups.values()].sort((left, right) =>
    left.supplierId === null ? 1 : right.supplierId === null ? -1 : left.name.localeCompare(right.name, "pt-BR"));
}

/** "2 cx de 10 (20 un)" ou "5 un" quando a embalagem é de 1. */
export function packText(quantity: number, pack: number): string {
  if (pack === 1) return `${decimal(quantity)} un`;
  const packs = quantity / pack;
  return Number.isInteger(packs) ? `${decimal(packs)} cx de ${decimal(pack)} (${decimal(quantity)} un)` : `${decimal(quantity)} un (fora da caixa de ${decimal(pack)})`;
}

/** De onde vem o a caminho: pedidos enviados, notas em conferência ou os dois. */
function incomingNote(product: SuggestionProduct): string {
  if (product.incoming === 0) return "";
  if (product.ordered === 0) return " (nota em conferência)";
  if (product.ordered >= product.incoming) return " (pedido enviado)";
  return ` (${decimal(product.ordered)} de pedido enviado, o resto de nota em conferência)`;
}

/** Os itens do pedido de um fornecedor, com as quantidades já ajustadas. */
export function orderItems(group: SupplierGroup, adjustments: Adjustments): { productId: string; quantity: number }[] {
  return group.products.map((product) => ({ productId: product.id, quantity: quantityOf(product, adjustments) }));
}

/** A conta do produto, por extenso. */
export function suggestionSteps(product: SuggestionProduct): { label: string; formula: string }[] {
  const available = product.stock + product.incoming;
  const steps = [
    { label: "Estoque disponível", formula: `${decimal(product.stock)} em estoque + ${decimal(product.incoming)} a caminho${incomingNote(product)} = ${decimal(available)}` },
    { label: "Entra na sugestão", formula: `${decimal(available)} está no mínimo (${decimal(product.minimum)}) ou abaixo dele${product.locked ? "; mínimo e máximo travados à mão" : ""}` },
    { label: "Falta para o máximo", formula: `${decimal(product.maximum)} − ${decimal(available)} = ${decimal(product.needed)}` },
  ];
  steps.push(
    product.pack === 1
      ? { label: "Embalagem", formula: `Comprado por unidade: ${decimal(product.suggested)} un` }
      : { label: "Embalagem", formula: `${decimal(product.needed)} ÷ ${decimal(product.pack)} por caixa → ${decimal(product.packs)} cx = ${decimal(product.suggested)} un (arredonda para caixa fechada)` },
  );
  return steps;
}

const cell = (value: string | number | null) => {
  const text = value === null ? "" : typeof value === "number" ? String(value).replace(".", ",") : value;
  return /[";\n]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
};

/** A planilha (CSV com ponto e vírgula, para o Excel em português) dos produtos que continuam na lista. */
export function suggestionCsv(groups: SupplierGroup[], adjustments: Adjustments): string {
  const lines = [["Fornecedor", "Código", "Código do fornecedor", "Código de barras", "Produto", "Caixas", "Unidades por caixa", "Quantidade (un)", "Último custo (un)", "Total"]];
  for (const group of groups) {
    for (const product of group.products) {
      const quantity = quantityOf(product, adjustments);
      const packs = quantity / product.pack;
      lines.push([
        group.name, product.code, product.supplierCode, product.barcode, product.name,
        product.pack === 1 || !Number.isInteger(packs) ? null : packs, product.pack, quantity, product.lastCost,
        product.lastCost === null ? null : Math.round(quantity * product.lastCost * 100) / 100,
      ].map(cell));
    }
  }
  return `﻿${lines.map((line) => line.join(";")).join("\r\n")}\r\n`;
}
