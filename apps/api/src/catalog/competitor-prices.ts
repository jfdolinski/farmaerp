// Preços da concorrência vindos do Catálogo, arrumados para as telas: as vendas da cidade da filial
// primeiro (depois as outras), do menor preço para o maior, com menor, média e maior.

export interface CompetitorPrice {
  sold_at: string | null;
  store_name: string;
  company_name: string;
  address: string;
  district: string;
  city: string;
  state: string;
  description: string;
  ncm: string;
  doc_number: string;
  distance_km: number | null;
  list_price: number | null;
  discount: number | null;
  price: number;
  same_city: boolean;
}

export interface CompetitorSummary {
  count: number;
  min: number;
  average: number;
  max: number;
}

export interface CompetitorProduct {
  product_id: string;
  prices: CompetitorPrice[];
  /** Todas as vendas; sem nenhuma, null. */
  all: CompetitorSummary | null;
  /** Só as da cidade da filial; sem nenhuma, null. */
  city: CompetitorSummary | null;
}

const fold = (value: string) =>
  value
    .normalize('NFD')
    .replace(/[̀-ͯ]/g, '')
    .trim()
    .toUpperCase();

const text = (value: unknown, max = 300): string => (typeof value === 'string' ? value.trim().slice(0, max) : '');

function money(value: unknown): number | null {
  const number = typeof value === 'number' ? value : typeof value === 'string' && value.trim() !== '' ? Number(value) : NaN;
  return Number.isFinite(number) ? Math.round(number * 100) / 100 : null;
}

function date(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const parsed = new Date(value);
  return Number.isNaN(parsed.getTime()) ? null : parsed.toISOString();
}

export function summarize(prices: CompetitorPrice[]): CompetitorSummary | null {
  if (prices.length === 0) return null;
  const values = prices.map((p) => p.price);
  const total = values.reduce((sum, value) => sum + value, 0);
  return {
    count: values.length,
    min: Math.min(...values),
    average: Math.round((total / values.length) * 100) / 100,
    max: Math.max(...values),
  };
}

/** As vendas de um item como o Catálogo mandou, arrumadas; venda sem preço válido fica de fora. */
export function arrangePrices(raw: Record<string, unknown>[], branchCity: string | null, branchState: string | null = null): CompetitorPrice[] {
  const city = branchCity ? fold(branchCity) : '';
  const uf = branchState ? fold(branchState) : '';
  const prices: CompetitorPrice[] = [];
  for (const item of raw) {
    const price = money(item.price);
    if (price === null || price <= 0) continue;
    const itemCity = text(item.city, 100);
    const itemState = text(item.uf, 2).toUpperCase();
    prices.push({
      sold_at: date(item.sold_at),
      store_name: text(item.store_name, 200),
      company_name: text(item.company_name, 200),
      address: text(item.address),
      district: text(item.district, 100),
      city: itemCity,
      state: itemState,
      description: text(item.description),
      ncm: text(item.ncm, 10),
      doc_number: text(item.doc_number, 20),
      distance_km: money(item.distance_km),
      list_price: money(item.list_price),
      discount: money(item.discount),
      price,
      // Mesmo nome de cidade em outro estado não conta (a UF vazia de um dos lados não impede).
      same_city: city !== '' && fold(itemCity) === city && (uf === '' || itemState === '' || itemState === uf),
    });
  }
  return prices.sort(
    (x, y) =>
      Number(y.same_city) - Number(x.same_city) ||
      x.price - y.price ||
      (y.sold_at ?? '').localeCompare(x.sold_at ?? ''),
  );
}

/** O resumo de um produto para a Análise de preço: sem a lista das vendas, com a data da mais recente. */
export interface CompetitorDigest {
  product_id: string;
  all: CompetitorSummary & { latest: string | null };
  city: (CompetitorSummary & { latest: string | null }) | null;
}

/** Só os produtos com preço da concorrência; a lista completa de cada um é pedida ao abrir o produto. */
export function digestPrices(items: CompetitorProduct[]): CompetitorDigest[] {
  const latest = (prices: CompetitorPrice[]) =>
    prices.reduce<string | null>((last, p) => (p.sold_at !== null && (last === null || p.sold_at > last) ? p.sold_at : last), null);
  return items.flatMap((item) =>
    item.all === null
      ? []
      : [{
          product_id: item.product_id,
          all: { ...item.all, latest: latest(item.prices) },
          city: item.city && { ...item.city, latest: latest(item.prices.filter((p) => p.same_city)) },
        }],
  );
}

export function competitorProduct(
  productId: string,
  raw: Record<string, unknown>[],
  branchCity: string | null,
  branchState: string | null = null,
): CompetitorProduct {
  const prices = arrangePrices(raw, branchCity, branchState);
  return { product_id: productId, prices, all: summarize(prices), city: summarize(prices.filter((p) => p.same_city)) };
}
