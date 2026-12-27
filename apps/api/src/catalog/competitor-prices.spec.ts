import { arrangePrices, competitorProduct, digestPrices } from './competitor-prices.js';

const sale = (price: unknown, city: string, extra: Record<string, unknown> = {}) => ({
  price,
  city,
  uf: 'pr',
  store_name: `Loja ${city}`,
  sold_at: '2026-12-03T14:37:54.380Z',
  ...extra,
});

describe('preços da concorrência', () => {
  it('a cidade da filial vem primeiro (sem acento nem caixa), depois o menor preço e a venda mais nova', () => {
    const prices = arrangePrices(
      [
        sale(13.9, 'LONDRINA'),
        sale(15, 'CURITIBA', { sold_at: '2026-12-01T10:00:00Z' }),
        sale(15, 'Curitiba', { sold_at: '2026-12-04T10:00:00Z' }),
        sale('12.5', 'SÃO JOSÉ DOS PINHAIS'),
        sale(14, 'curitiba'),
      ],
      'Curitíba',
    );
    expect(prices.map((p) => [p.city, p.price, p.same_city])).toEqual([
      ['curitiba', 14, true],
      ['Curitiba', 15, true],
      ['CURITIBA', 15, true],
      ['SÃO JOSÉ DOS PINHAIS', 12.5, false],
      ['LONDRINA', 13.9, false],
    ]);
    expect(prices[0].state).toBe('PR');
  });

  it('venda sem preço válido fica de fora; menor, média e maior de todas e da cidade', () => {
    const product = competitorProduct('p1', [sale(0, 'CURITIBA'), sale('abc', 'CURITIBA'), sale(10, 'CURITIBA'), sale(13.33, 'CURITIBA'), sale(20, 'LONDRINA')], 'Curitiba');
    expect(product.prices).toHaveLength(3);
    expect(product.all).toEqual({ count: 3, min: 10, average: 14.44, max: 20 });
    expect(product.city).toEqual({ count: 2, min: 10, average: 11.67, max: 13.33 });
  });

  it('cidade de mesmo nome em outro estado não é a da filial', () => {
    const prices = arrangePrices([sale(10, 'Toledo', { uf: 'PR' }), sale(9, 'TOLEDO', { uf: 'SP' }), sale(11, 'Toledo', { uf: '' })], 'Toledo', 'PR');
    expect(prices.map((p) => [p.price, p.state, p.same_city])).toEqual([
      [10, 'PR', true],
      [11, '', true],
      [9, 'SP', false],
    ]);
  });

  it('resumo da análise: só quem tem preço, com a venda mais recente de todas e da cidade', () => {
    const items = [
      competitorProduct('p1', [sale(10, 'CURITIBA', { sold_at: '2026-12-01T10:00:00Z' }), sale(12, 'LONDRINA', { sold_at: '2026-12-05T10:00:00Z' })], 'Curitiba'),
      competitorProduct('p2', [], 'Curitiba'),
      competitorProduct('p3', [sale(9, 'LONDRINA', { sold_at: 'sem data' })], 'Curitiba'),
    ];
    expect(digestPrices(items)).toEqual([
      {
        product_id: 'p1',
        all: { count: 2, min: 10, average: 11, max: 12, latest: '2026-12-05T10:00:00.000Z' },
        city: { count: 1, min: 10, average: 10, max: 10, latest: '2026-12-01T10:00:00.000Z' },
      },
      { product_id: 'p3', all: { count: 1, min: 9, average: 9, max: 9, latest: null }, city: null },
    ]);
  });

  it('sem vendas, sem resumo; sem cidade da filial, nenhuma é da cidade', () => {
    expect(competitorProduct('p1', [], 'Curitiba')).toEqual({ product_id: 'p1', prices: [], all: null, city: null });
    const product = competitorProduct('p1', [sale(10, 'CURITIBA')], null);
    expect(product.prices[0].same_city).toBe(false);
    expect(product.city).toBeNull();
  });
});
