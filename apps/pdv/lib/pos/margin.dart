/// Margem mínima da venda: a mesma conta da central (app.sale_margin), conferida pelos casos de
/// packages/margin-cases/cases.json. Tudo em inteiros: nada de ponto flutuante no caixa.
library;

/// Item da conta: o total do item em centavos (depois dos descontos), o desconto do PBM em centavos
/// (0 sem PBM), a quantidade em milésimos e o custo médio em milionésimos de real (null: sem custo).
typedef MarginItem = ({int totalCents, int pbmDiscountCents, int quantityMilli, int? costMicros});

/// Resultado: vendido e custo em centavos (só dos itens com custo), a margem em centésimos de ponto
/// (2250 = 22,5%; null quando não há o que medir) e se ficou abaixo do mínimo.
typedef SaleMargin = ({int revenueCents, int costCents, int? marginBp, bool below});

/// Divisão inteira com a metade indo para longe do zero (como o round do PostgreSQL).
int _roundDiv(int numerator, int denominator) {
  final half = (2 * numerator.abs() + denominator) ~/ (2 * denominator);
  return numerator < 0 ? -half : half;
}

/// Margem = (vendido - custo) / vendido, sobre a venda inteira. O item com PBM conta pelo valor
/// antes do desconto do programa; o item sem custo conhecido (vazio ou zero) fica fora dos dois
/// lados. [minBp] null: margem mínima desligada (nunca fica abaixo).
SaleMargin saleMargin(Iterable<MarginItem> items, int? minBp) {
  var revenue = 0;
  var cost = 0;
  for (final item in items) {
    final unit = item.costMicros;
    if (unit == null || unit <= 0) continue;
    revenue += item.totalCents + item.pbmDiscountCents;
    // milésimos x milionésimos de real = 10^-9 real; o centavo é 10^-2.
    cost += _roundDiv(item.quantityMilli * unit, 10000000);
  }
  final margin = revenue > 0 ? _roundDiv((revenue - cost) * 10000, revenue) : null;
  return (revenueCents: revenue, costCents: cost, marginBp: margin, below: margin != null && minBp != null && margin < minBp);
}
