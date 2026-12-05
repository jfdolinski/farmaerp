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

/// Faixas da cor da lucratividade na filial, em centésimos de ponto (4000 = 40%): a partir de
/// [blueBp] é azul, de [greenBp] verde, de [yellowBp] amarelo; abaixo, vermelho.
typedef ProfitBands = ({int blueBp, int greenBp, int yellowBp});

/// Cor da lucratividade do item: a mesma conta da central (app.profit_band), conferida pelos casos
/// de packages/margin-cases/cases.json. [priceCents]: o que o item rende depois dos descontos;
/// [quantityMilli] e [costMicros]: a quantidade e o custo médio. Devolve 'blue', 'green', 'yellow',
/// 'red' ou 'black' (vendido abaixo do custo); null sem custo conhecido ou sem as faixas.
String? profitBand({required int priceCents, required int quantityMilli, required int? costMicros, required ProfitBands? bands}) {
  if (costMicros == null || costMicros <= 0 || bands == null) return null;
  // Custo do item em décimos de milésimo de centavo, para comparar sem arredondar: milésimos x
  // milionésimos de real = 10^-9 real.
  final costNano = quantityMilli * costMicros;
  final priceNano = priceCents * 10000000;
  if (costNano <= 0) return null;
  if (priceNano < costNano) return 'black';
  final marginBp = _roundDiv((priceNano - costNano) * 10000, priceNano);
  if (marginBp >= bands.blueBp) return 'blue';
  if (marginBp >= bands.greenBp) return 'green';
  if (marginBp >= bands.yellowBp) return 'yellow';
  return 'red';
}
