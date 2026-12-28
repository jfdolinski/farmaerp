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

/// Situação do caixa, para a tela sem venda.
enum CashierStatus {
  open,
  blocked,
  closed;

  /// PDV antigo não manda: vale como aberto.
  static CashierStatus of(Object? code) => values.firstWhere((status) => status.name == code, orElse: () => open);
}

/// O que o PDV espera ou respondeu na identificação do cliente.
enum CustomerStep {
  none,

  /// CPF enviado: o operador confirma.
  waiting,
  refused,
  notFound,
  offline,

  /// O operador pediu para o cliente escolher o PIN.
  newPin;

  static CustomerStep of(Object? code) => values.firstWhere((step) => step.name == code, orElse: () => none);
}

int _int(Object? value) => value is int ? value : 0;
String _text(Object? value) => value is String ? value : '';
Iterable<Map<String, dynamic>> _maps(Object? value) => value is List ? value.whereType<Map<String, dynamic>>() : const [];

class DisplayItem {
  const DisplayItem({required this.name, required this.quantityMilli, required this.unitCents, required this.discountCents, required this.totalCents, this.byWeight = false});

  factory DisplayItem.fromJson(Map<String, dynamic> json) => DisplayItem(
    name: _text(json['name']),
    quantityMilli: _int(json['quantity']),
    unitCents: _int(json['unit']),
    discountCents: _int(json['discount']),
    totalCents: _int(json['total']),
    byWeight: json['weight'] == true,
  );

  final String name;
  final int quantityMilli;

  /// Vendido por peso: a quantidade é o peso em quilos.
  final bool byWeight;
  final int unitCents;
  final int discountCents;
  final int totalCents;

  Map<String, Object?> toJson() =>
      {'name': name, 'quantity': quantityMilli, 'unit': unitCents, 'discount': discountCents, 'total': totalCents, if (byWeight) 'weight': true};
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
    this.cashier = CashierStatus.open,
    this.customer = '',
    this.customerRef = '',
    this.step = CustomerStep.none,
    this.canIdentify = false,
    this.appUrl = '',
    this.invoiceDocument = '',
    this.canInvoiceDocument = false,
    this.askInvoiceDocument = false,
    this.pixCode = '',
    this.pixCents = 0,
    this.pixReceiver = '',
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
    cashier: CashierStatus.of(json['cashier']),
    customer: _text(json['customer']),
    customerRef: _text(json['customer_ref']),
    step: CustomerStep.of(json['step']),
    canIdentify: json['identify'] == true,
    appUrl: _text(json['app_url']),
    invoiceDocument: _text(json['doc']),
    canInvoiceDocument: json['can_doc'] == true,
    askInvoiceDocument: json['ask_doc'] == true,
    pixCode: _text(json['pix']),
    pixCents: _int(json['pix_cents']),
    pixReceiver: _text(json['pix_receiver']),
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
  final CashierStatus cashier;

  /// Só o primeiro nome do cliente da venda (vazio sem cliente).
  final String customer;

  /// Muda a cada cliente: os saldos de um nunca ficam na tela do outro. Não identifica ninguém.
  final String customerRef;
  final CustomerStep step;

  /// O cliente pode informar o CPF agora.
  final bool canIdentify;

  /// Onde o app procura a atualização dele (vazio: PDV antigo).
  final String appUrl;

  /// CPF ou CNPJ na nota, mascarado (vazio: sem).
  final String invoiceDocument;

  /// O cliente pode pôr o CPF na nota agora (PDV antigo: false, e vale o "Informar meu CPF").
  final bool canInvoiceDocument;

  /// O caixa está perguntando "CPF na nota?": o tablet abre o teclado sozinho.
  final bool askInvoiceDocument;

  /// Pix copia e cola do pagamento em aberto (vazio: sem Pix por QR Code). O tablet mostra o QR.
  final String pixCode;

  /// Valor e quem recebe, para o cliente conferir antes de pagar.
  final int pixCents;
  final String pixReceiver;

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
    'cashier': cashier.name,
    'customer': customer,
    'customer_ref': customerRef,
    'step': step.name,
    'identify': canIdentify,
    'app_url': appUrl,
    'doc': invoiceDocument,
    'can_doc': canInvoiceDocument,
    'ask_doc': askInvoiceDocument,
    if (pixCode.isNotEmpty) ...{'pix': pixCode, 'pix_cents': pixCents, 'pix_receiver': pixReceiver},
  };
}
