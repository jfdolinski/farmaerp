/** Separa o preço em reais e centavos, para os centavos saírem em fonte menor. */
export function priceParts(value: number): { reais: string; cents: string } {
  const total = Math.round(value * 100);
  return {
    reais: Math.floor(total / 100).toLocaleString("pt-BR"),
    cents: String(total % 100).padStart(2, "0"),
  };
}

/** Percentual de desconto sobre o preço de tabela, com uma casa; nulo quando não há desconto. */
export function discountPercent(price: number, listPrice: number | null | undefined): string | null {
  if (!listPrice || listPrice <= 0 || price >= listPrice) return null;
  const percent = (1 - price / listPrice) * 100;
  if (percent < 0.05) return null;
  return percent.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: 1 });
}
