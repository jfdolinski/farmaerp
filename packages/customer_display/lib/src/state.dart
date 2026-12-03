/// O que a tela do cliente mostra. Só o necessário: nada de documento, telefone, endereço ou conta.
enum DisplayPhase {
  /// Caixa livre (ou fechado).
  idle,

  /// Venda aberta, incluindo itens.
  sale,

  /// Pagamento.
  paying,

  /// Venda concluída há pouco.
  done;

  static DisplayPhase of(Object? code) => values.firstWhere((phase) => phase.name == code, orElse: () => idle);
}

int _int(Object? value) => value is int ? value : 0;
String _text(Object? value) => value is String ? value : '';
Iterable<Map<String, dynamic>> _maps(Object? value) => value is List ? value.whereType<Map<String, dynamic>>() : const [];

class DisplayItem {
  const DisplayItem({required this.name, required this.quantityMilli, required this.unitCents, required this.discountCents, required this.totalCents});

  factory DisplayItem.fromJson(Map<String, dynamic> json) => DisplayItem(
    name: _text(json['name']),
    quantityMilli: _int(json['quantity']),
    unitCents: _int(json['unit']),
    discountCents: _int(json['discount']),
    totalCents: _int(json['total']),
  );

  final String name;
  final int quantityMilli;
  final int unitCents;
  final int discountCents;
  final int totalCents;

  Map<String, Object?> toJson() =>
      {'name': name, 'quantity': quantityMilli, 'unit': unitCents, 'discount': discountCents, 'total': totalCents};
}

class DisplayState {
  const DisplayState({
    this.phase = DisplayPhase.idle,
    this.store = '',
    this.items = const [],
    this.subtotalCents = 0,
    this.discountCents = 0,
    this.totalCents = 0,
    this.payments = const [],
    this.remainingCents = 0,
    this.changeCents = 0,
  });

  /// Campo que falta ou que não conhece não derruba o tablet: o PDV atualiza antes do app.
  factory DisplayState.fromJson(Map<String, dynamic> json) => DisplayState(
    phase: DisplayPhase.of(json['phase']),
    store: _text(json['store']),
    items: [for (final item in _maps(json['items'])) DisplayItem.fromJson(item)],
    subtotalCents: _int(json['subtotal']),
    discountCents: _int(json['discount']),
    totalCents: _int(json['total']),
    payments: [for (final p in _maps(json['payments'])) (label: _text(p['label']), cents: _int(p['cents']))],
    remainingCents: _int(json['remaining']),
    changeCents: _int(json['change']),
  );

  final DisplayPhase phase;
  final String store;
  final List<DisplayItem> items;
  final int subtotalCents;
  final int discountCents;
  final int totalCents;
  final List<({String label, int cents})> payments;
  final int remainingCents;
  final int changeCents;

  Map<String, Object?> toJson() => {
    'phase': phase.name,
    'store': store,
    'items': [for (final item in items) item.toJson()],
    'subtotal': subtotalCents,
    'discount': discountCents,
    'total': totalCents,
    'payments': [for (final p in payments) {'label': p.label, 'cents': p.cents}],
    'remaining': remainingCents,
    'change': changeCents,
  };
}
