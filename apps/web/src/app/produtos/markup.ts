/**
 * Margem e markup, as duas em %, sobre o mesmo custo e preço:
 * - margem é sobre o preço: preço = custo ÷ (1 − margem);
 * - markup é sobre o custo: preço = custo × (1 + markup).
 * Só a margem é gravada; o markup é a mesma conta vista pelo custo.
 */

const round2 = (value: number) => Math.round(value * 100) / 100;

/** Markup da margem (margem de 0 a menos de 100). */
export const markupFromMargin = (margin: number): number | null => (margin >= 0 && margin < 100 ? round2((margin / (100 - margin)) * 100) : null);

/** Margem do markup (markup zero ou mais). */
export const marginFromMarkup = (markup: number): number | null => (markup >= 0 ? round2((markup / (100 + markup)) * 100) : null);

/** Preço pelo markup sobre o custo. */
export const priceFromMarkup = (cost: number, markup: number): number => round2(cost * (1 + markup / 100));

/** Markup que o preço dá sobre o custo. */
export const markupFromPrice = (cost: number, price: number): number => round2((price / cost - 1) * 100);
