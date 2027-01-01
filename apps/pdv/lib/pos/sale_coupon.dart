/// Cupom de desconto da venda (retaguarda, aba Cupons), reservado na central: a venda confirma a
/// reserva. Desconta do valor final, depois das promoções e do desconto do caixa, só nos produtos dos
/// departamentos participantes.
class SaleCoupon {
  const SaleCoupon({
    required this.reservationId,
    required this.code,
    required this.name,
    required this.percent,
    required this.value,
    required this.minTotalCents,
    this.oncePerCustomer = false,
    this.customerId,
    this.departmentIds = const [],
  });

  /// Como a central responde à reserva. [customerId]: o cliente da venda na hora da reserva.
  factory SaleCoupon.fromJson(Map<String, dynamic> json, {String? customerId}) => SaleCoupon(
    reservationId: json['reservation_id']! as String,
    code: json['code']! as String,
    name: json['name']! as String,
    percent: json['discount_kind'] == 'percent',
    value: ((json['discount_value']! as num) * 100).round(),
    minTotalCents: (((json['min_total'] as num?) ?? 0) * 100).round(),
    oncePerCustomer: json['once_per_customer'] == true,
    customerId: customerId ?? json['customer_id'] as String?,
    departmentIds: [for (final item in (json['departments'] as List? ?? const [])) (item as Map)['id'] as String],
  );

  /// Para a venda em andamento guardada no caixa: o mesmo formato da central.
  Map<String, Object?> toJson() => {
    'reservation_id': reservationId,
    'code': code,
    'name': name,
    'discount_kind': percent ? 'percent' : 'amount',
    'discount_value': value / 100,
    'min_total': minTotalCents / 100,
    'once_per_customer': oncePerCustomer,
    'customer_id': customerId,
    'departments': [for (final id in departmentIds) {'id': id}],
  };

  final String reservationId;
  final String code;
  final String name;

  /// [value] em centésimos de ponto percentual (1000 = 10%); falso, em centavos.
  final bool percent;
  final int value;
  final int minTotalCents;

  /// Um uso por cliente: a reserva vale só para o cliente da venda na hora.
  final bool oncePerCustomer;
  final String? customerId;

  /// Departamentos participantes; vazio: todos os produtos.
  final List<String> departmentIds;

  bool includes(Object? departmentId) => departmentIds.isEmpty || departmentIds.contains(departmentId);

  /// Parte do cupom em cada item, dado quanto cada um paga já com os outros descontos ([netCents]; zero
  /// para quem não participa). Abaixo da compra mínima, nada. A soma fecha no centavo com o valor do
  /// cupom, a parte nunca passa do item e a venda nunca fica zerada.
  List<int> shares(List<int> netCents) {
    final base = netCents.fold(0, (sum, cents) => sum + cents);
    if (base <= 1 || base < minTotalCents) return List.filled(netCents.length, 0);
    // Mesmo arredondamento da central: meio centavo sobe.
    var amount = percent ? (2 * base * value + 10000) ~/ 20000 : value;
    if (amount >= base) amount = base - 1;
    return splitShares(amount, netCents);
  }
}

/// Divide [amount] na proporção do que cada item paga. A soma fecha no centavo e, com [amount] até a
/// soma dos itens, a parte nunca passa do item.
List<int> splitShares(int amount, List<int> netCents) {
  final base = netCents.fold(0, (sum, cents) => sum + cents);
  final result = <int>[];
  var before = 0;
  var given = 0;
  for (final cents in netCents) {
    before += cents;
    final upTo = base == 0 ? 0 : (2 * amount * before + base) ~/ (2 * base);
    result.add(upTo - given);
    given = upTo;
  }
  return result;
}

/// Cupom que o cliente ganhou com a venda, para imprimir.
class EarnedCoupon {
  const EarnedCoupon({
    required this.code,
    required this.name,
    required this.percent,
    required this.value,
    required this.minTotalCents,
    required this.expiresOn,
    this.departments = const [],
  });

  factory EarnedCoupon.fromJson(Map<String, dynamic> json) => EarnedCoupon(
    code: json['code']! as String,
    name: json['name']! as String,
    percent: json['discount_kind'] == 'percent',
    value: ((json['discount_value']! as num) * 100).round(),
    minTotalCents: (((json['min_total'] as num?) ?? 0) * 100).round(),
    expiresOn: json['expires_on']! as String,
    departments: [for (final item in (json['departments'] as List? ?? const [])) (item as Map)['name'] as String],
  );

  final String code;
  final String name;
  final bool percent;
  final int value;
  final int minTotalCents;

  /// Último dia em que vale (aaaa-mm-dd).
  final String expiresOn;
  final List<String> departments;
}
