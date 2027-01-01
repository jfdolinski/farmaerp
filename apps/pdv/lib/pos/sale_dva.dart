import 'money.dart';
import 'sale_coupon.dart' show splitShares;

/// Concorrente da loja (retaguarda, Descontos, aba DVA).
typedef DvaCompetitor = ({String id, String name});

/// O que a janela do DVA precisa saber da central. [availableCents]: quanto ainda cabe nesta venda (o
/// saldo do mês e o máximo por venda).
class DvaOptions {
  const DvaOptions({required this.competitors, required this.remainingCents, required this.availableCents, this.maxPerSaleCents});

  factory DvaOptions.fromJson(Map<String, dynamic> json) {
    int cents(Object? value) => ((value! as num) * 100).round();
    return DvaOptions(
      competitors: [for (final item in json['competitors']! as List) (id: (item as Map)['id'] as String, name: item['name'] as String)],
      remainingCents: cents(json['remaining']),
      availableCents: cents(json['available']),
      maxPerSaleCents: json['max_per_sale'] == null ? null : cents(json['max_per_sale']),
    );
  }

  final List<DvaCompetitor> competitors;
  final int remainingCents;
  final int availableCents;
  final int? maxPerSaleCents;
}

/// Desconto DVA (verba adicional) lançado na venda e reservado na central: cobre o preço do concorrente
/// num produto ou na nota toda. É o último desconto: leva o preço até o do concorrente, nunca abaixo, e
/// nunca passa do que foi reservado. O produto é um só, mesmo dividido em mais de um item (lotes).
class SaleDva {
  const SaleDva({
    required this.reservationId,
    required this.competitorName,
    required this.competitorPriceCents,
    required this.reservedCents,
    this.productId,
    this.contents,
  });

  /// Para a venda em andamento guardada no caixa.
  factory SaleDva.fromJson(Map<String, dynamic> json) => SaleDva(
    reservationId: json['reservation_id']! as String,
    competitorName: json['competitor_name']! as String,
    competitorPriceCents: json['competitor_price_cents']! as int,
    reservedCents: json['reserved_cents']! as int,
    productId: json['product_id'] as String?,
    contents: json['contents'] as String?,
  );

  Map<String, Object?> toJson() => {
    'reservation_id': reservationId,
    'competitor_name': competitorName,
    'competitor_price_cents': competitorPriceCents,
    'reserved_cents': reservedCents,
    'product_id': productId,
    'contents': contents,
  };

  final String reservationId;
  final String competitorName;

  /// Da unidade do produto ou, na nota toda, da compra inteira.
  final int competitorPriceCents;
  final int reservedCents;

  /// Vazio: nota toda.
  final String? productId;

  /// Na nota toda, os produtos e as quantidades comparados: se mudarem, o preço do concorrente não vale mais.
  final String? contents;

  bool get wholeSale => productId == null;

  /// Quanto o concorrente cobra por esta quantidade (na nota toda, a compra inteira).
  int competitorTotalCents(int quantityMilli) => wholeSale ? competitorPriceCents : lineGrossCents(competitorPriceCents, quantityMilli);

  /// Parte do DVA em cada item, dado quanto cada um paga já com os outros descontos ([netCents]; zero para
  /// quem não participa).
  List<int> shares(List<int> netCents, int quantityMilli) {
    final base = netCents.fold(0, (sum, cents) => sum + cents);
    final difference = base - competitorTotalCents(quantityMilli);
    final amount = difference < reservedCents ? difference : reservedCents;
    return amount <= 0 ? List.filled(netCents.length, 0) : splitShares(amount, netCents);
  }
}
