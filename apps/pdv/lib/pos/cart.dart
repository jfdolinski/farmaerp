import 'package:uuid/uuid.dart';

import '../local/local_database.dart';
import 'controlled.dart';
import 'credit.dart';
import 'credit_engine.dart';
import 'discount_engine.dart';
import 'money.dart';
import 'pos_auth.dart';
import 'sale_coupon.dart';
import 'sale_dva.dart';

/// Meios de pagamento desta etapa. Cartão e PIX são registrados à mão (maquininha à parte).
enum PaymentMethod {
  cash('cash', 'Dinheiro'),
  creditCard('credit_card', 'Cartão de crédito'),
  debitCard('debit_card', 'Cartão de débito'),
  pix('pix', 'PIX'),
  agreement('agreement', 'Convênio'),
  returnCredit('return_credit', 'Crédito de devolução'),
  storeCredit('store_credit', 'Crediário'),
  cashback('cashback', 'Cashback');

  const PaymentMethod(this.code, this.label);

  final String code;
  final String label;
}

/// PBM no item: a quantidade e o preço que o programa autorizou, e o preço por unidade que o cliente
/// paga. O desconto do programa vale sozinho no item (sem os automáticos nem o manual).
class PbmLine {
  const PbmLine({required this.quantityMilli, required this.listPriceCents, required this.pbmPriceCents});

  final int quantityMilli;
  final int listPriceCents;
  final int pbmPriceCents;

  /// Desconto do programa no item, na mesma conta da central: quantidade × (preço − preço do programa).
  int get discountCents => ((listPriceCents - pbmPriceCents) * quantityMilli / 1000).round();
}

/// CPF ou cartão do beneficiário mascarado: só os 3 últimos à mostra.
String maskPbmDocument(String document) =>
    document.length <= 3 ? document : '${'*' * (document.length - 3)}${document.substring(document.length - 3)}';

/// PBM da venda: a autorização do programa (uma por venda) e o beneficiário mascarado.
class PbmSale {
  PbmSale({
    required this.authorizationId,
    required this.programName,
    required this.beneficiaryMasked,
    this.externalId,
  });

  final String authorizationId;
  final String programName;
  final String beneficiaryMasked;
  final String? externalId;

  /// Venda com que o programa já confirmou: a mesma venda usa o mesmo id se a gravação precisar
  /// de outra tentativa (a NF-e recusada, por exemplo).
  String? confirmedSaleId;
}

class CartLine {
  CartLine({required this.product, required this.quantityMilli, required this.unitPriceCents});

  SaleProduct product;
  int quantityMilli;

  /// Quantidade para a tela e o papel: o peso (0,350 kg) ou o número.
  String get quantityText => formatQuantity(quantityMilli, byWeight: product.soldByWeight);

  /// Lote lido pelo código de barras do lote: a venda tira o estoque deste lote. No controlado, o
  /// lote que vale é o da liberação ([controlled]); antes dela, o lido só vem marcado na janela da receita.
  String? batchId;
  String? batchNumber;

  /// Lote que a venda leva para a central.
  String? get saleBatchId => product.controlledClass != null ? controlled?.batch?.id : batchId;

  /// Taxa de entrega: o preço é o da entrega (do Flow ou digitado), não o do cadastro.
  bool deliveryFee = false;

  /// Preço atual da loja: muda no recálculo.
  int unitPriceCents;

  /// Desconto manual (operador ou supervisor), por cima dos automáticos.
  int manualDiscountCents = 0;

  /// Descontos automáticos do motor de regras, refeitos a cada mudança na venda.
  int autoDiscountCents = 0;
  List<AppliedDiscount> autoApplied = const [];

  /// PBM do item: o preço do programa substitui os outros descontos.
  PbmLine? pbm;

  /// Parte do cupom de desconto da venda neste item (Cart.applyCouponDiscount).
  int couponDiscountCents = 0;

  /// Parte do desconto DVA neste item (Cart.applyCouponDiscount).
  int dvaDiscountCents = 0;

  /// Desconto do item: o do PBM, ou os automáticos, o manual, a parte do cupom e o DVA; nunca acima do item.
  int get discountCents {
    final sum = discountBeforeDvaCents + (pbm == null ? dvaDiscountCents : 0);
    return sum > grossCents ? grossCents : sum;
  }

  /// O desconto sem o DVA, que é o último.
  int get discountBeforeDvaCents {
    final sum = discountBeforeCouponCents + (pbm == null ? couponDiscountCents : 0);
    return sum > grossCents ? grossCents : sum;
  }

  /// O desconto sem o cupom da venda.
  int get discountBeforeCouponCents {
    final program = pbm;
    final sum = program != null ? program.discountCents : autoDiscountCents + manualDiscountCents;
    return sum > grossCents ? grossCents : sum;
  }

  /// Departamento do produto (cupom por departamento).
  Object? get departmentId => product.discountSubject['department_id'];

  /// Desconto manual como fração do bruto: é ele que o recálculo mantém quando preço ou quantidade mudam.
  double? discountRate;

  /// Forma como a pessoa lançou o desconto manual (percent, amount ou final_price); sobe com a venda
  /// para a central contar a mais usada de cada pessoa.
  String? discountMode;

  /// Grava o desconto manual em centavos e a fração que o recálculo mantém. Sem [mode], fica a forma
  /// que já estava (recálculo); sem desconto, não há forma.
  void setDiscount(int cents, {String? mode}) {
    manualDiscountCents = cents;
    discountRate = cents <= 0 || grossCents == 0 ? null : cents / grossCents;
    discountMode = cents <= 0 ? null : mode ?? discountMode;
  }

  /// Liberação do desconto feita no PDV por outra pessoa (supervisor).
  ({String supervisorId, String supervisorName, String reason})? release;

  /// Controlado: receita, comprador e lote (ou a liberação pendente), com o farmacêutico que liberou.
  ControlledRelease? controlled;

  /// Venda com estoque negativo liberada: quem liberou (quem vendeu, com a permissão, ou o
  /// supervisor), o saldo da hora e, sem internet, há quantos minutos o terminal não sincroniza.
  ({String supervisorId, String supervisorName, int? minutesOffline, int? stockMilli})? zeroStockRelease;

  /// Item sem estoque que ainda espera a liberação (veio de um orçamento sem ela).
  bool needsStockRelease = false;

  /// Orçamentos juntados no caixa: o vendedor e o orçamento de origem do item.
  String? sellerId;
  String? sellerName;
  String? quoteId;

  /// Conferência do orçamento: quanto deste item já foi lido (null quando o item não é conferido:
  /// fora do orçamento, serviço ou taxa de entrega).
  int? checkedMilli;

  /// Quanto falta conferir deste item.
  int get uncheckedMilli => checkedMilli == null || checkedMilli! >= quantityMilli ? 0 : quantityMilli - checkedMilli!;

  /// Desconto manual em centésimos de ponto percentual (850 = 8,5%).
  int get discountBp => grossCents == 0 ? 0 : (manualDiscountCents * 10000 / grossCents).ceil();

  int get grossCents => lineGrossCents(unitPriceCents, quantityMilli);
  int get totalCents => grossCents - discountCents;

  /// Vendedor do item (informação, não é alerta).
  String? get sellerNote => sellerName == null ? null : 'Vendedor: $sellerName';

  /// Alertas do item (promoção, estoque, liberações, controlado): a tela mostra em destaque.
  List<String> get alerts => [for (final warning in warnings) if (warning != sellerNote) warning];

  /// Avisos do item, para a tela.
  List<String> get warnings => [
    if (pbm != null) 'PBM: ${formatCents(pbm!.pbmPriceCents)} por unidade (economia de ${formatCents(pbm!.discountCents)})',
    for (final applied in autoApplied) '${applied.name}: -${formatCents(applied.amountCents)}',
    if (couponDiscountCents > 0) 'Cupom: -${formatCents(couponDiscountCents)}',
    if (dvaDiscountCents > 0) 'DVA: -${formatCents(dvaDiscountCents)}',
    if (product.status == 'on_order') 'Produto por encomenda',
    if (product.status == 'blocked') 'Produto bloqueado para compra: vende só o que há em estoque',
    if (zeroStockRelease != null)
      'Estoque negativo liberado por ${zeroStockRelease!.supervisorName}'
          '${zeroStockRelease!.minutesOffline == null ? '' : ' (${zeroStockRelease!.minutesOffline} min sem internet)'}'
    else if (needsStockRelease)
      'Sem estoque (saldo ${product.stockMilli < 0 ? '-' : ''}${formatMilli(product.stockMilli.abs())}): precisa de liberação'
    else if (product.stockMilli <= 0)
      'Sem estoque na loja',
    ?sellerNote,
    if (release != null) 'Desconto liberado por ${release!.supervisorName}',
    if (product.controlledClass != null && controlled == null)
      'Controlado: falta a receita (pedida ao finalizar)'
    else if (controlled != null && controlled!.isPending)
      'Controlado sem saldo em lote: liberado por ${controlled!.pharmacistName}, dados do SNGPC pendentes'
    else if (controlled != null)
      'Controlado · lote ${controlled!.batch!.number} · ${controlled!.form!.type.label} · liberado por ${controlled!.pharmacistName}',
  ];
}

class Payment {
  Payment({
    required this.method,
    required this.amountCents,
    this.cardBrand,
    this.authorizationCode,
    this.agreementId,
    this.agreementName,
    this.agreementRegistration,
    this.returnId,
    this.returnCode,
    this.creditBalanceCents,
    this.installments,
    this.dependentId,
    this.dependentName,
    this.creditRelease,
    this.reservationId,
    this.formId,
    this.formName,
    this.receivedCents,
    this.splitPart,
    this.splitOf,
  });

  final PaymentMethod method;
  final int amountCents;
  final String? cardBrand;
  final String? authorizationCode;
  final String? agreementId;
  final String? agreementName;
  final String? agreementRegistration;

  /// Crédito de devolução usado (documento D) e o saldo dele na hora da busca.
  final String? returnId;
  final String? returnCode;
  final int? creditBalanceCents;

  /// Crediário: as parcelas mostradas ao cliente, o dependente que comprou e quem liberou acima do
  /// limite do operador.
  final List<ScheduledInstallment>? installments;
  final String? dependentId;
  final String? dependentName;
  final ({String supervisorId, String supervisorName, String reason})? creditRelease;

  /// Cashback: a reserva feita na central (a venda confirma).
  final String? reservationId;

  /// Forma de pagamento cadastrada na retaguarda (nula sem o cadastro): o id sobe com a venda e o
  /// nome aparece na tela e no comprovante.
  final String? formId;
  final String? formName;

  /// Conta dividida, no dinheiro: o que a pessoa entregou quando passou da parte dela. O pagamento
  /// fica só com a parte e o troco dela sai na hora (só aparece na tela e no comprovante).
  final int? receivedCents;

  /// Conta dividida: de quem é o pagamento ("Parte 1 de 3"). Sai do pagamento se a divisão é cancelada.
  int? splitPart;
  int? splitOf;

  /// Conta dividida: este pagamento completou a parte da pessoa (ela fica paga mesmo se o total mudar).
  bool splitClosed = false;

  /// Troco dado na hora a quem pagou a parte dele no dinheiro (conta dividida).
  int get splitChangeCents => receivedCents == null || receivedCents! <= amountCents ? 0 : receivedCents! - amountCents;

  /// Nome que o operador vê: o da forma cadastrada ou o do tipo.
  String get label => formName ?? method.label;

  /// O mesmo pagamento com outro valor (conta dividida: só a parte, guardando o que foi entregue).
  Payment withAmount(int amountCents, {int? receivedCents}) => Payment(
    method: method,
    amountCents: amountCents,
    cardBrand: cardBrand,
    authorizationCode: authorizationCode,
    agreementId: agreementId,
    agreementName: agreementName,
    agreementRegistration: agreementRegistration,
    returnId: returnId,
    returnCode: returnCode,
    creditBalanceCents: creditBalanceCents,
    installments: installments,
    dependentId: dependentId,
    dependentName: dependentName,
    creditRelease: creditRelease,
    reservationId: reservationId,
    formId: formId,
    formName: formName,
    receivedCents: receivedCents,
    splitPart: splitPart,
    splitOf: splitOf,
  );
}

/// Cliente identificado na venda (com os convênios dele).
class SaleCustomer {
  const SaleCustomer({
    required this.id,
    required this.name,
    required this.code,
    this.documentMasked,
    this.agreements = const [],
    this.groupId,
    this.birthDate,
    this.credit,
    this.abcCurve,
    this.purchaseEmailTo,
    this.whatsappPhoneEnd,
    this.phone,
    this.address,
    this.defaultPaymentFormId,
  });

  /// Cliente a partir do cadastro como a central manda (e o banco local guarda).
  factory SaleCustomer.fromData(String id, Map<String, dynamic> data) => SaleCustomer(
    id: id,
    name: data['name']! as String,
    code: data['code']! as int,
    documentMasked: maskDocument(data['document'] as String?),
    agreements: ((data['agreements'] as List?) ?? const []).cast<Map<String, dynamic>>(),
    groupId: data['customer_group_id'] as String?,
    birthDate: data['birth_date'] as String?,
    credit: CreditAccount.fromJson(data['credit']),
    abcCurve: data['abc_curve'] as String?,
    purchaseEmailTo: data['purchase_email_to'] as String?,
    whatsappPhoneEnd: data['whatsapp_phone_end'] as String?,
    phone: data['phone'] as String?,
    address: SaleCustomer.addressOf(data),
    defaultPaymentFormId: data['default_payment_form_id'] as String?,
  );

  /// Endereço do cadastro numa linha (rua, número, complemento, bairro, cidade/UF), para a entrega.
  static String? addressOf(Map<String, Object?> data) {
    String? part(String key) {
      final value = (data[key] as String?)?.trim();
      return value == null || value.isEmpty ? null : value;
    }

    final street = [part('street'), part('street_number')].whereType<String>().join(', ');
    final city = [part('city'), part('state')].whereType<String>().join('/');
    final text = [if (street.isNotEmpty) street, part('complement'), part('district'), if (city.isNotEmpty) city]
        .whereType<String>()
        .join(' - ');
    return text.isEmpty ? null : text;
  }

  final String id;
  final String name;
  final int code;
  final String? documentMasked;
  final List<Map<String, dynamic>> agreements;

  /// Grupo de clientes e nascimento, para os descontos por grupo e de aniversariante.
  final String? groupId;
  final String? birthDate;

  /// Crediário como a central mandou (sem o que o terminal ainda não enviou).
  final CreditAccount? credit;

  /// Curva ABC do cliente na filial do terminal (A, B ou C; sem compras na filial, nenhuma).
  final String? abcCurve;

  /// Para onde a nota vai por e-mail, mascarado (j***@gmail.com). Nulo: a compra não vai por e-mail.
  final String? purchaseEmailTo;

  /// Final do telefone que recebe a nota por WhatsApp (só os últimos dígitos). Nulo: o cliente não
  /// autorizou ou não tem telefone. A filial ainda precisa enviar (LocalDatabase.saleWhatsapp).
  final String? whatsappPhoneEnd;

  /// Telefone e endereço do cadastro: preenchem a entrega.
  final String? phone;
  final String? address;

  /// Forma de pagamento padrão do cadastro: já vem marcada no pagamento.
  final String? defaultPaymentFormId;
}

/// Formas da entrega.
const deliveryModes = {'normal': 'Normal', 'express': 'Expressa', 'scheduled': 'Agendada'};

/// Forma de pagamento combinada para o entregador receber.
const deliveryMethods = [PaymentMethod.cash, PaymentMethod.creditCard, PaymentMethod.debitCard, PaymentMethod.pix];

/// Entrega da venda (ou do orçamento): sobe com a venda e a central manda ao Flow.
class SaleDelivery {
  const SaleDelivery({
    required this.address,
    this.reference,
    this.contactName,
    this.phone,
    this.note,
    this.mode = 'normal',
    this.scheduledFor,
    this.feeCents = 0,
    this.feeSource,
    this.onDelivery = false,
    this.planned = const [],
    this.changeForCents,
  });

  /// Entrega que veio com o orçamento (como a central guarda).
  factory SaleDelivery.fromJson(Map<String, dynamic> json) {
    int cents(Object? value) => value == null ? 0 : ((value as num) * 100).round();
    return SaleDelivery(
      address: json['address'] as String,
      reference: json['reference'] as String?,
      contactName: json['contact_name'] as String?,
      phone: json['phone'] as String?,
      note: json['note'] as String?,
      mode: json['mode'] as String? ?? 'normal',
      scheduledFor: json['scheduled_for'] == null ? null : DateTime.parse(json['scheduled_for'] as String),
      feeCents: cents(json['fee']),
      feeSource: json['fee_source'] as String?,
      onDelivery: json['payment_on_delivery'] == true,
      planned: [
        for (final p in (json['payments'] as List? ?? const []).cast<Map<String, dynamic>>())
          (method: PaymentMethod.values.firstWhere((m) => m.code == p['method']), cents: cents(p['amount'])),
      ],
      changeForCents: json['change_for'] == null ? null : cents(json['change_for']),
    );
  }

  final String address;

  /// Ponto de referência para o entregador.
  final String? reference;
  final String? contactName;

  /// Só os números, com DDD.
  final String? phone;
  final String? note;

  /// normal, express ou scheduled (com [scheduledFor]).
  final String mode;
  final DateTime? scheduledFor;

  /// Taxa de entrega (entra na venda como o produto da taxa) e de onde veio: 'flow' ou 'manual'.
  final int feeCents;
  final String? feeSource;

  /// O entregador recebe; [planned] é a forma combinada e [changeForCents], o troco para (dinheiro).
  final bool onDelivery;
  final List<({PaymentMethod method, int cents})> planned;
  final int? changeForCents;

  int get plannedCents => planned.fold(0, (sum, p) => sum + p.cents);
  int get plannedCashCents => planned.where((p) => p.method == PaymentMethod.cash).fold(0, (sum, p) => sum + p.cents);

  static String _money(int cents) => (cents / 100).toStringAsFixed(2);

  Map<String, Object?> _common() => {
    'address': address,
    'reference': reference,
    'contact_name': contactName,
    'phone': phone,
    'note': note,
    'mode': mode,
    if (scheduledFor != null) 'scheduled_for': scheduledFor!.toUtc().toIso8601String(),
    'fee': _money(feeCents),
    'fee_source': ?feeSource,
    'payment_on_delivery': onDelivery,
    if (onDelivery && changeForCents != null) 'change_for': _money(changeForCents!),
  };

  /// Entrega da venda (os pagamentos combinados são os da própria venda).
  Map<String, Object?> payload(String saleId) => {'sale_id': saleId, ..._common()};

  /// Entrega do orçamento: leva a forma combinada para o caixa.
  Map<String, Object?> quotePayload(String quoteId) => {
    'quote_id': quoteId,
    'delivery': {
      ..._common(),
      'payments': [
        if (onDelivery)
          for (final p in planned) {'method': p.method.code, 'amount': _money(p.cents)},
      ],
    },
  };

  /// Para a tela e o comprovante.
  String get summary {
    final match = RegExp(r'^(\d{2})(\d{4,5})(\d{4})$').firstMatch(phone ?? '');
    String two(int v) => v.toString().padLeft(2, '0');
    final when = scheduledFor?.toLocal();
    return [
      'Entrega ${deliveryModes[mode]?.toLowerCase() ?? mode}: $address',
      if (reference != null) 'ref.: $reference',
      if (when != null) 'para ${two(when.day)}/${two(when.month)} às ${two(when.hour)}:${two(when.minute)}',
      ?contactName,
      if (match != null) '(${match[1]}) ${match[2]}-${match[3]}',
      if (onDelivery) 'pagar na entrega',
      if (note != null) 'obs.: $note',
    ].join(' · ');
  }
}

/// Venda em montagem.
class Cart {
  final lines = <CartLine>[];
  final payments = <Payment>[];
  SaleCustomer? customer;

  /// CPF ou CNPJ na nota, só os números (o CNPJ pode ter letras). Null: consumidor não identificado.
  String? invoiceDocument;

  /// O PDV já perguntou "CPF na nota?" nesta venda (pergunta uma vez, ao ir para o pagamento).
  bool invoiceDocumentAsked = false;

  /// Vendedor que atende (pedido a cada venda ou orçamento novo).
  LocalUser? seller;

  /// Cupom antigo digitado no caixa (regra de desconto do tipo cupom).
  String? coupon;

  /// Cupom da retaguarda (aba Cupons), reservado na central.
  SaleCoupon? saleCoupon;

  /// Quanto o cupom desconta na venda; zero abaixo da compra mínima.
  int get couponDiscountCents => lines.fold(0, (sum, line) => sum + line.couponDiscountCents);

  /// Refaz a parte do cupom e a do DVA em cada item, com os outros descontos de agora.
  void applyCouponDiscount() {
    final shares = couponSharesOf([for (final line in lines) line.discountBeforeCouponCents]);
    for (var index = 0; index < lines.length; index += 1) {
      lines[index].couponDiscountCents = shares[index];
    }
    final dva = dvaSharesOf([for (final line in lines) line.discountBeforeDvaCents]);
    for (var index = 0; index < lines.length; index += 1) {
      lines[index].dvaDiscountCents = dva[index];
    }
  }

  /// Descontos DVA da venda: um por produto e um da nota toda.
  final dvas = <SaleDva>[];

  /// Junta na central os lançamentos DVA desta venda (máximo por venda).
  String dvaRef = const Uuid().v7();

  int get dvaDiscountCents => lines.fold(0, (sum, line) => sum + line.dvaDiscountCents);

  /// O item pode ter DVA? O do PBM e a taxa de entrega ficam de fora.
  static bool allowsDva(CartLine line) => line.pbm == null && !line.deliveryFee;

  /// Lançamento deste produto ou, sem [productId], da nota toda.
  SaleDva? dvaOf(String? productId) => dvas.where((dva) => dva.productId == productId).firstOrNull;

  /// O que a nota toda compara com o concorrente: produtos e quantidades que podem ter DVA.
  String get dvaContents {
    final quantities = <String, int>{};
    for (final line in lines.where(allowsDva)) {
      quantities.update(line.product.id, (sum) => sum + line.quantityMilli, ifAbsent: () => line.quantityMilli);
    }
    return [for (final id in quantities.keys.toList()..sort()) '$id:${quantities[id]}'].join(',');
  }

  /// Parte do DVA em cada item se os outros descontos fossem estes.
  List<int> dvaSharesOf(List<int> discountCents) {
    final result = List.filled(lines.length, 0);
    for (final part in _dvaParts(discountCents)) {
      for (var index = 0; index < lines.length; index += 1) {
        result[index] += part.shares[index];
      }
    }
    return result;
  }

  /// Quanto cada lançamento desconta agora, na ordem da conta: os dos produtos e depois o da nota.
  List<({SaleDva dva, int cents})> get dvaAmounts => [
    for (final part in _dvaParts([for (final line in lines) line.discountBeforeDvaCents]))
      (dva: part.dva, cents: part.shares.fold(0, (sum, cents) => sum + cents)),
  ];

  /// Nosso preço de agora para comparar com o concorrente: com todos os outros descontos e sem o
  /// lançamento que está sendo trocado. Sem [productId], a nota toda.
  int dvaBaseCents(String? productId) {
    var total = 0;
    for (final line in lines.where(allowsDva)) {
      if (productId == null || line.product.id == productId) total += line.grossCents - line.discountBeforeDvaCents;
    }
    if (productId != null) return total;
    return total - dvaAmounts.where((part) => !part.dva.wholeSale).fold(0, (sum, part) => sum + part.cents);
  }

  /// Quantidade do produto que pode ter DVA.
  int dvaQuantityOf(String productId) => lines
      .where((line) => allowsDva(line) && line.product.id == productId)
      .fold(0, (sum, line) => sum + line.quantityMilli);

  List<({SaleDva dva, List<int> shares})> _dvaParts(List<int> discountCents) {
    if (dvas.isEmpty) return const [];
    final net = [
      for (var index = 0; index < lines.length; index += 1)
        allowsDva(lines[index]) ? lines[index].grossCents - discountCents[index] : 0,
    ];
    final parts = <({SaleDva dva, List<int> shares})>[];
    for (final dva in [...dvas.where((dva) => !dva.wholeSale), ...dvas.where((dva) => dva.wholeSale)]) {
      final id = dva.productId;
      final shares = dva.shares([
        for (var index = 0; index < lines.length; index += 1) id == null || lines[index].product.id == id ? net[index] : 0,
      ], id == null ? 0 : dvaQuantityOf(id));
      for (var index = 0; index < lines.length; index += 1) {
        net[index] -= shares[index];
      }
      parts.add((dva: dva, shares: shares));
    }
    return parts;
  }

  /// Parte do cupom em cada item se os outros descontos fossem estes. O item do PBM e a taxa de entrega
  /// ficam de fora.
  List<int> couponSharesOf(List<int> discountCents) {
    final coupon = saleCoupon;
    if (coupon == null) return List.filled(lines.length, 0);
    return coupon.shares([
      for (var index = 0; index < lines.length; index += 1)
        lines[index].pbm != null || lines[index].deliveryFee || !coupon.includes(lines[index].departmentId)
            ? 0
            : lines[index].grossCents - discountCents[index],
    ]);
  }

  /// Conta dividida em partes iguais: quantas pessoas (null: sem divisão). Continua uma venda e uma
  /// nota só; cada pagamento leva de quem é.
  int? splitCount;

  /// Orçamento que esta venda fecha.
  String? quoteId;
  String? quoteCode;

  /// Conferência do orçamento puxado no caixa: ligada ao puxar, com os registros que vão para a
  /// auditoria da venda (quantidade digitada, reinício, produto fora do orçamento) e a liberação do
  /// supervisor para finalizar sem conferir tudo.
  bool checkout = false;

  /// Venda de pedido separado (canal): itens e dados que vieram preenchidos no pedido não mudam;
  /// finaliza pela entrega. [lockedDelivery]: campos da entrega travados (address, contact, phone, note).
  bool locked = false;
  final lockedDelivery = <String>{};
  final checkoutEvents = <Map<String, Object?>>[];
  ({String supervisorId, String supervisorName, String at})? checkoutRelease;

  /// Venda abaixo da margem mínima liberada por outra pessoa: quem liberou e a margem (em
  /// centésimos de ponto) que ela viu. Se a venda piorar depois, a liberação deixa de valer.
  ({String supervisorId, String supervisorName, int marginBp})? marginRelease;

  /// Itens do orçamento que ainda faltam conferir.
  List<CartLine> get checkoutPending => [for (final line in lines) if (line.uncheckedMilli > 0) line];

  /// Unidades conferidas e esperadas (em milésimos) dos itens conferidos. Por peso, o pacote conta um.
  ({int checked, int expected}) get checkoutProgress => lines.where((line) => line.checkedMilli != null).fold(
    (checked: 0, expected: 0),
    (sum, line) => (
      checked: sum.checked + (line.product.soldByWeight
          ? (line.uncheckedMilli == 0 ? 1000 : 0)
          : line.checkedMilli! > line.quantityMilli ? line.quantityMilli : line.checkedMilli!),
      expected: sum.expected + (line.product.soldByWeight ? 1000 : line.quantityMilli),
    ),
  );

  /// O que sobe para a central depois da venda: os registros e o fim (liberação ou conferida).
  Map<String, Object?> checkoutPayload(String saleId, {required String operatorId, required DateTime now}) {
    final release = checkoutRelease;
    return {
      'sale_id': saleId,
      'events': [
        ...checkoutEvents,
        if (release != null)
          {'kind': 'release', 'user_id': release.supervisorId, 'at': release.at}
        else
          {'kind': 'complete', 'user_id': operatorId, 'at': now.toUtc().toIso8601String()},
      ],
    };
  }

  /// Entrega pedida para esta venda (balcão; o pedido do Flow já tem a dele).
  SaleDelivery? delivery;

  /// Pedido do Flow puxado: como entregar e pagar, o contato e a observação, para o caixa ver até
  /// concluir a venda.
  String? orderNote;

  /// Documento fiscal da venda: 65 NFC-e (cupom) ou 55 NF-e (DANFE A4, cliente PJ).
  String fiscalModel = '65';

  /// PBM aplicado na venda (a autorização do programa).
  PbmSale? pbm;

  /// Economia do PBM na venda.
  int get pbmBenefitCents => lines.fold(0, (sum, line) => sum + (line.pbm == null ? 0 : line.discountCents));

  /// Quanto deste produto já está na venda.
  int quantityOf(String productId) =>
      lines.where((line) => line.product.id == productId).fold(0, (sum, line) => sum + line.quantityMilli);

  bool get isEmpty => lines.isEmpty;
  int get subtotalCents => lines.fold(0, (sum, line) => sum + line.grossCents);
  int get discountCents => lines.fold(0, (sum, line) => sum + line.discountCents);
  int get totalCents => subtotalCents - discountCents;
  int get paidCents => payments.fold(0, (sum, payment) => sum + payment.amountCents);
  int get remainingCents => totalCents - paidCents > 0 ? totalCents - paidCents : 0;

  /// Troco: só sai do dinheiro, e nunca passa do que foi pago em dinheiro.
  int get changeCents {
    final over = paidCents - totalCents;
    if (over <= 0) return 0;
    final cash = payments.where((p) => p.method == PaymentMethod.cash).fold(0, (sum, p) => sum + p.amountCents);
    return over < cash ? over : cash;
  }

  /// O que foi pago a mais em cartão ou PIX não vira troco: precisa ser corrigido.
  bool get overpaidWithoutCash => paidCents - totalCents > changeCents;

  /// Quanto deste crédito de devolução já está lançado nesta venda.
  int creditInCart(String returnId) =>
      payments.where((p) => p.returnId == returnId).fold(0, (sum, p) => sum + p.amountCents);

  /// Quanto deste lote já está na venda (controlados liberados e itens lidos pelo código do lote).
  int quantityOfBatch(String batchId) => lines
      .where((line) => line.saleBatchId == batchId)
      .fold(0, (sum, line) => sum + line.quantityMilli);

  /// Acrescenta o produto (ou soma no item igual que já está na venda). Controlado só entra com a
  /// liberação do farmacêutico, e cada um fica no seu item (receita e lote próprios).
  /// No orçamento, o controlado entra sem a receita (ela é do caixa) ([quote]).
  /// [merge] falso mantém o item separado (desconto próprio vindo do orçamento, por exemplo).
  CartLine add(SaleProduct product, {int quantityMilli = 1000, ControlledRelease? controlled, bool quote = false, bool merge = true}) {
    // O controlado entra sem a receita: ela é pedida ao finalizar (e conferida em buildSale).
    if (!quote && controlled != null && product.controlledClass == null) throw const PosException('FA986');
    // Consumo interno, brinde e imobilizado não são vendidos no caixa.
    if (!product.sellable) throw const PosException('FA694');
    if (product.priceCents == null) throw const PosException('FA974');
    if (quantityMilli <= 0) throw const PosException('FA975');
    // Código lido com fracionamento (caixa com 10, por exemplo) vale a fração. No controlado, a
    // quantidade já vem contada da janela da receita.
    final quantity = product.barcodeFractionMilli == null || controlled != null
        ? quantityMilli
        : (quantityMilli * product.barcodeFractionMilli! / 1000).round();
    for (final line in lines) {
      // Por peso, cada pesagem é um item.
      if (merge && !product.soldByWeight && controlled == null && line.controlled == null && line.pbm == null && line.product.id == product.id && line.batchId == product.batchId && line.manualDiscountCents == 0 &&
          line.zeroStockRelease == null && !line.needsStockRelease && line.quoteId == null) {
        line.quantityMilli += quantity;
        return line;
      }
    }
    final line = CartLine(product: product, quantityMilli: quantity, unitPriceCents: product.priceCents!)
      ..controlled = controlled
      ..batchId = product.batchId
      ..batchNumber = product.batchNumber;
    lines.add(line);
    return line;
  }

  void clear() {
    lines.clear();
    payments.clear();
    splitCount = null;
    customer = null;
    invoiceDocument = null;
    invoiceDocumentAsked = false;
    seller = null;
    quoteId = null;
    quoteCode = null;
    orderNote = null;
    checkout = false;
    locked = false;
    lockedDelivery.clear();
    checkoutEvents.clear();
    checkoutRelease = null;
    marginRelease = null;
    delivery = null;
    fiscalModel = '65';
    pbm = null;
    coupon = null;
    saleCoupon = null;
    dvas.clear();
    dvaRef = const Uuid().v7();
  }
}

/// Venda pronta para gravar: o que vai para a central e o que fica no comprovante.
class SaleDraft {
  SaleDraft({required this.payload, required this.code, required this.itemRows});

  final Map<String, Object?> payload;
  final String code;
  final List<Map<String, Object?>> itemRows;
}

/// Monta a venda no formato que a central confere (as contas batem centavo a centavo).
SaleDraft buildSale({
  required Cart cart,
  required LocalCashSession session,
  required LocalUser operator,
  required int number,
  required int terminalNumber,
  required DateTime now,
  String? saleId,
}) {
  if (cart.isEmpty) throw const PosException('FA975');
  // Controlado sem receita nem liberação não sai do caixa.
  if (cart.lines.any((line) => line.product.controlledClass != null && line.controlled == null)) throw const PosException('FA986');
  if (cart.payments.any((p) => p.method == PaymentMethod.agreement) && cart.customer == null) throw const PosException('FA983');
  if (cart.paidCents < cart.totalCents || cart.overpaidWithoutCash) throw const PosException('FA972');
  const uuid = Uuid();
  double money(int cents) => cents / 100;
  double quantity(int milli) => milli / 1000;

  final items = <Map<String, Object?>>[];
  final rows = <Map<String, Object?>>[];
  for (var index = 0; index < cart.lines.length; index += 1) {
    final line = cart.lines[index];
    final id = uuid.v7();
    items.add({
      'id': id,
      'line': index + 1,
      'product_id': line.product.id,
      'barcode_id': line.product.barcodeId,
      'quantity': quantity(line.quantityMilli),
      'unit_price': money(line.unitPriceCents),
      'discount': money(line.discountCents),
      // No item do PBM, os automáticos não valem (o desconto é do programa).
      'auto_discount': money(line.pbm == null ? line.autoDiscountCents : 0),
      if (line.couponDiscountCents > 0) 'coupon_discount': money(line.couponDiscountCents),
      if (line.dvaDiscountCents > 0) 'dva_discount': money(line.dvaDiscountCents),
      'pbm': line.pbm == null || cart.pbm == null
          ? null
          : {'authorization_id': cart.pbm!.authorizationId, 'discount': money(line.discountCents)},
      'discount_rules': line.pbm != null || line.autoApplied.isEmpty
          ? null
          : [for (final applied in line.autoApplied) {'rule_id': applied.ruleId, 'amount': money(applied.amountCents)}],
      'total': money(line.totalCents),
      'discount_mode': line.manualDiscountCents > 0 && line.pbm == null ? line.discountMode : null,
      'batch_id': line.saleBatchId,
      'release': line.release == null ? null : {'supervisor_id': line.release!.supervisorId, 'reason': line.release!.reason},
      'zero_stock_release': line.zeroStockRelease == null
          ? null
          : {
              'supervisor_id': line.zeroStockRelease!.supervisorId,
              'minutes_offline': line.zeroStockRelease!.minutesOffline,
              'stock': line.zeroStockRelease!.stockMilli == null ? null : quantity(line.zeroStockRelease!.stockMilli!),
            },
      'seller_id': line.sellerId,
      'quote_id': line.quoteId,
      'controlled': line.controlled?.toJson(),
    });
    rows.add({
      'id': id,
      'line': index + 1,
      'product_id': line.product.id,
      'product_code': line.product.code,
      'product_name': line.product.name,
      'quantity_milli': line.quantityMilli,
      'unit_price_cents': line.unitPriceCents,
      'discount_cents': line.discountCents,
      'total_cents': line.totalCents,
    });
  }

  // O troco sai do primeiro pagamento em dinheiro. Na conta dividida, é de quem pagou por último (as
  // outras pessoas lançaram só a parte): sai do último pagamento em dinheiro.
  var change = cart.changeCents;
  final ordered = cart.splitCount == null ? cart.payments : cart.payments.reversed;
  final changeAt = ordered.where((p) => p.method == PaymentMethod.cash && change > 0 && change < p.amountCents).firstOrNull;
  final payments = <Map<String, Object?>>[];
  for (final payment in cart.payments) {
    final changeHere = identical(payment, changeAt) ? change : 0;
    change -= changeHere;
    payments.add({
      'id': uuid.v7(),
      'method': payment.method.code,
      'amount': money(payment.amountCents),
      'change': money(changeHere),
      'card_brand': payment.cardBrand,
      'authorization_code': payment.authorizationCode,
      'agreement_id': payment.agreementId,
      'agreement_registration': payment.agreementRegistration,
      'return_id': payment.returnId,
      'reservation_id': payment.reservationId,
      if (payment.formId != null) 'payment_form_id': payment.formId,
      // Conta dividida: de quem é o pagamento (vai junto no JSON da venda; a central ignora a chave e
      // a nota não muda).
      if (payment.splitPart != null) ...{'split_part': payment.splitPart, 'split_of': payment.splitOf},
      if (payment.method == PaymentMethod.storeCredit) ...{
        'installments': [for (final installment in payment.installments ?? const <ScheduledInstallment>[]) installment.toJson()],
        'dependent_id': payment.dependentId,
        'release': payment.creditRelease == null
            ? null
            : {'supervisor_id': payment.creditRelease!.supervisorId, 'reason': payment.creditRelease!.reason},
      },
    });
  }
  if (change > 0) throw const PosException('FA972');

  return SaleDraft(
    code: '$terminalNumber-${number.toString().padLeft(6, '0')}',
    itemRows: rows,
    payload: {
      'id': saleId ?? uuid.v7(),
      'number': number,
      'cash_session_id': session.id,
      'operator_id': operator.id,
      'customer_id': cart.customer?.id,
      'seller_id': cart.seller?.id,
      // Fica no caixa (para montar a nota de novo) e sobe à parte, como sale_invoice_document.
      'invoice_document': cart.invoiceDocument,
      'quote_id': cart.quoteId,
      'sold_at': now.toUtc().toIso8601String(),
      'fiscal_model': cart.fiscalModel,
      'items': items,
      'payments': payments,
      'subtotal': money(cart.subtotalCents),
      'discount_total': money(cart.discountCents),
      'coupon': cart.coupon,
      // A venda confirma a reserva do cupom na central.
      if (cart.couponDiscountCents > 0) 'coupon_use': {'reservation_id': cart.saleCoupon!.reservationId},
      // E a das verbas DVA: quanto cada lançamento descontou.
      if (cart.dvaDiscountCents > 0)
        'dva_uses': [
          for (final part in cart.dvaAmounts)
            if (part.cents > 0) {'reservation_id': part.dva.reservationId, 'amount': money(part.cents), 'product_id': part.dva.productId},
        ],
      'total': money(cart.totalCents),
      // Venda abaixo da margem mínima: quem liberou (a central confere de novo).
      if (cart.marginRelease != null) 'margin_release': {'supervisor_id': cart.marginRelease!.supervisorId},
    },
  );
}

/// Orçamento pronto para gravar e subir. As contas batem como as da venda.
SaleDraft buildQuote({
  required Cart cart,
  required int number,
  required int terminalNumber,
  required DateTime now,
  int? cardNumber,
}) {
  if (cart.isEmpty) throw const PosException('FA975');
  final seller = cart.seller;
  if (seller == null) throw const PosException('FA881');
  if (cardNumber != null && (cardNumber < 1 || cardNumber > 9999)) throw const PosException('FA882');
  // Controlado só sai do orçamento com a receita lançada (o caixa reaproveita).
  if (cart.lines.any((line) => line.product.controlledClass != null && line.controlled == null)) throw const PosException('FA986');
  const uuid = Uuid();
  double money(int cents) => cents / 100;
  final items = [
    for (var index = 0; index < cart.lines.length; index += 1)
      {
        'id': uuid.v7(),
        'line': index + 1,
        'product_id': cart.lines[index].product.id,
        'quantity': cart.lines[index].quantityMilli / 1000,
        'unit_price': money(cart.lines[index].unitPriceCents),
        'discount': money(cart.lines[index].discountCents),
        'total': money(cart.lines[index].totalCents),
        'release': cart.lines[index].release == null
            ? null
            : {'supervisor_id': cart.lines[index].release!.supervisorId, 'reason': cart.lines[index].release!.reason},
        // Liberação do estoque negativo feita no orçamento: o caixa não pede de novo.
        'zero_stock_release': cart.lines[index].zeroStockRelease == null
            ? null
            : {
                'supervisor_id': cart.lines[index].zeroStockRelease!.supervisorId,
                'stock': cart.lines[index].zeroStockRelease!.stockMilli == null ? null : cart.lines[index].zeroStockRelease!.stockMilli! / 1000,
              },
        // Receita e lote do controlado: o caixa reaproveita enquanto valerem. Tem dados pessoais:
        // vai só pela outbox, nunca para o log.
        'batch_id': cart.lines[index].controlled?.batch?.id,
        'controlled': cart.lines[index].controlled?.toJson(),
      },
  ];
  return SaleDraft(
    code: 'O$terminalNumber-${number.toString().padLeft(6, '0')}',
    itemRows: const [],
    payload: {
      'id': uuid.v7(),
      'number': number,
      'seller_id': seller.id,
      'customer_id': cart.customer?.id,
      'card_number': cardNumber,
      'quoted_at': now.toUtc().toIso8601String(),
      'items': items,
      'subtotal': money(cart.subtotalCents),
      'discount_total': money(cart.discountCents),
      'total': money(cart.totalCents),
    },
  );
}
