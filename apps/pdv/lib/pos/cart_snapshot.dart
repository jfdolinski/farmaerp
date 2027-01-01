import '../local/local_database.dart';
import 'cart.dart';
import 'controlled.dart';
import 'credit_engine.dart';
import 'sale_coupon.dart';
import 'sale_dva.dart';

/// Venda (ou orçamento) em andamento guardada no banco local do caixa, para não se perder ao fechar
/// a janela, reiniciar ou cair a energia. Só sai do banco quando a venda é concluída ou cancelada.
/// Tem dados pessoais (cliente, receita): fica só no banco local, como a venda, nunca no log.
Map<String, Object?> cartSnapshot(Cart cart, {required bool paying}) {
  final delivery = cart.delivery;
  final pbm = cart.pbm;
  return {
    'version': 1,
    'paying': paying,
    'customer_id': cart.customer?.id,
    'invoice_document': cart.invoiceDocument,
    'invoice_document_asked': cart.invoiceDocumentAsked,
    'seller_id': cart.seller?.id,
    'coupon': cart.coupon,
    'sale_coupon': ?cart.saleCoupon?.toJson(),
    if (cart.dvas.isNotEmpty) ...{
      'dva_ref': cart.dvaRef,
      'dvas': [for (final dva in cart.dvas) dva.toJson()],
    },
    'quote_id': cart.quoteId,
    'quote_code': cart.quoteCode,
    'order_note': cart.orderNote,
    'checkout': cart.checkout,
    'locked': cart.locked,
    'locked_delivery': cart.lockedDelivery.toList(),
    'checkout_events': cart.checkoutEvents,
    if (cart.checkoutRelease case final r?)
      'checkout_release': {'supervisor_id': r.supervisorId, 'supervisor_name': r.supervisorName, 'at': r.at},
    'fiscal_model': cart.fiscalModel,
    if (pbm != null)
      'pbm': {
        'authorization_id': pbm.authorizationId,
        'program_name': pbm.programName,
        'beneficiary_masked': pbm.beneficiaryMasked,
        'external_id': pbm.externalId,
        'confirmed_sale_id': pbm.confirmedSaleId,
      },
    if (delivery != null)
      'delivery': {
        'address': delivery.address,
        'reference': delivery.reference,
        'contact_name': delivery.contactName,
        'phone': delivery.phone,
        'note': delivery.note,
        'mode': delivery.mode,
        'scheduled_for': delivery.scheduledFor?.toUtc().toIso8601String(),
        'fee_cents': delivery.feeCents,
        'fee_source': delivery.feeSource,
        'on_delivery': delivery.onDelivery,
        'planned': [for (final p in delivery.planned) {'method': p.method.code, 'cents': p.cents}],
        'change_for_cents': delivery.changeForCents,
      },
    'lines': [
      for (final line in cart.lines)
        {
          'product_id': line.product.id,
          'quantity_milli': line.quantityMilli,
          'unit_price_cents': line.unitPriceCents,
          'batch_id': line.batchId,
          'batch_number': line.batchNumber,
          'delivery_fee': line.deliveryFee,
          'manual_discount_cents': line.manualDiscountCents,
          'discount_rate': line.discountRate,
          'discount_mode': line.discountMode,
          if (line.pbm case final p?)
            'pbm': {'quantity_milli': p.quantityMilli, 'list_price_cents': p.listPriceCents, 'pbm_price_cents': p.pbmPriceCents},
          if (line.release case final r?)
            'release': {'supervisor_id': r.supervisorId, 'supervisor_name': r.supervisorName, 'reason': r.reason},
          'controlled': line.controlled?.toSnapshot(),
          if (line.zeroStockRelease case final z?)
            'zero_stock_release': {
              'supervisor_id': z.supervisorId, 'supervisor_name': z.supervisorName,
              'minutes_offline': z.minutesOffline, 'stock_milli': z.stockMilli,
            },
          'needs_stock_release': line.needsStockRelease,
          'seller_id': line.sellerId,
          'seller_name': line.sellerName,
          'quote_id': line.quoteId,
          'checked_milli': line.checkedMilli,
        },
    ],
    'payments': [
      for (final payment in cart.payments)
        {
          'method': payment.method.code,
          'form_id': payment.formId,
          'form_name': payment.formName,
          'amount_cents': payment.amountCents,
          'card_brand': payment.cardBrand,
          'authorization_code': payment.authorizationCode,
          'agreement_id': payment.agreementId,
          'agreement_name': payment.agreementName,
          'agreement_registration': payment.agreementRegistration,
          'return_id': payment.returnId,
          'return_code': payment.returnCode,
          'credit_balance_cents': payment.creditBalanceCents,
          'installments': payment.installments == null
              ? null
              : [for (final i in payment.installments!) {'number': i.number, 'due_date': i.dueDate, 'amount_cents': i.amountCents}],
          'dependent_id': payment.dependentId,
          'dependent_name': payment.dependentName,
          if (payment.creditRelease case final r?)
            'credit_release': {'supervisor_id': r.supervisorId, 'supervisor_name': r.supervisorName, 'reason': r.reason},
          'reservation_id': payment.reservationId,
          if (payment.receivedCents != null) 'received_cents': payment.receivedCents,
          if (payment.splitPart != null) ...{'split_part': payment.splitPart, 'split_of': payment.splitOf, 'split_closed': payment.splitClosed},
        },
    ],
    if (cart.splitCount != null) 'split_count': cart.splitCount,
  };
}

/// Monta a venda guardada de volta em [cart]. Produto que não está mais no caixa fica de fora
/// (conta em [missing]). Devolve também se a venda estava na tela de pagamento.
({bool paying, int missing}) restoreCartSnapshot(Map<String, dynamic> json, Cart cart, LocalDatabase database) {
  cart.clear();
  T? map<T>(Object? value, T Function(Map<String, dynamic>) build) =>
      value is Map ? build(value.cast<String, dynamic>()) : null;
  PaymentMethod method(Object? code) => PaymentMethod.values.firstWhere((m) => m.code == code);

  final customerId = json['customer_id'] as String?;
  final customerData = customerId == null ? null : database.customerById(customerId);
  if (customerId != null && customerData != null) cart.customer = SaleCustomer.fromData(customerId, customerData);
  cart.invoiceDocument = json['invoice_document'] as String?;
  cart.invoiceDocumentAsked = json['invoice_document_asked'] == true;
  final sellerId = json['seller_id'] as String?;
  cart.seller = sellerId == null ? null : database.userById(sellerId);
  cart.coupon = json['coupon'] as String?;
  cart.saleCoupon = map(json['sale_coupon'], SaleCoupon.fromJson);
  cart.dvaRef = json['dva_ref'] as String? ?? cart.dvaRef;
  cart.dvas.addAll([for (final dva in (json['dvas'] as List? ?? const [])) SaleDva.fromJson((dva as Map).cast<String, dynamic>())]);
  cart.quoteId = json['quote_id'] as String?;
  cart.quoteCode = json['quote_code'] as String?;
  cart.orderNote = json['order_note'] as String?;
  cart.checkout = json['checkout'] == true;
  cart.locked = json['locked'] == true;
  cart.lockedDelivery.addAll([for (final field in (json['locked_delivery'] as List? ?? const [])) '$field']);
  cart.checkoutEvents.addAll([for (final e in (json['checkout_events'] as List? ?? const [])) (e as Map).cast<String, Object?>()]);
  cart.checkoutRelease = map(json['checkout_release'], (r) => (
    supervisorId: r['supervisor_id']! as String,
    supervisorName: r['supervisor_name']! as String,
    at: r['at']! as String,
  ));
  cart.fiscalModel = json['fiscal_model'] as String? ?? '65';
  cart.pbm = map(json['pbm'], (p) => PbmSale(
    authorizationId: p['authorization_id']! as String,
    programName: p['program_name']! as String,
    beneficiaryMasked: p['beneficiary_masked']! as String,
    externalId: p['external_id'] as String?,
  )..confirmedSaleId = p['confirmed_sale_id'] as String?);
  cart.delivery = map(json['delivery'], (d) => SaleDelivery(
    address: d['address']! as String,
    reference: d['reference'] as String?,
    contactName: d['contact_name'] as String?,
    phone: d['phone'] as String?,
    note: d['note'] as String?,
    mode: d['mode'] as String? ?? 'normal',
    scheduledFor: DateTime.tryParse(d['scheduled_for'] as String? ?? ''),
    feeCents: d['fee_cents'] as int? ?? 0,
    feeSource: d['fee_source'] as String?,
    onDelivery: d['on_delivery'] == true,
    planned: [
      for (final p in (d['planned'] as List? ?? const []).cast<Map<String, dynamic>>())
        (method: method(p['method']), cents: p['cents']! as int),
    ],
    changeForCents: d['change_for_cents'] as int?,
  ));

  var missing = 0;
  for (final l in (json['lines'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    final product = database.saleProductById(l['product_id']! as String);
    if (product == null) {
      missing += 1;
      continue;
    }
    final line = CartLine(product: product, quantityMilli: l['quantity_milli']! as int, unitPriceCents: l['unit_price_cents']! as int)
      ..batchId = l['batch_id'] as String?
      ..batchNumber = l['batch_number'] as String?
      ..deliveryFee = l['delivery_fee'] == true
      ..manualDiscountCents = l['manual_discount_cents'] as int? ?? 0
      ..discountRate = (l['discount_rate'] as num?)?.toDouble()
      ..discountMode = l['discount_mode'] as String?
      ..pbm = map(l['pbm'], (p) => PbmLine(
            quantityMilli: p['quantity_milli']! as int,
            listPriceCents: p['list_price_cents']! as int,
            pbmPriceCents: p['pbm_price_cents']! as int,
          ))
      ..release = map(l['release'], (r) => (
            supervisorId: r['supervisor_id']! as String,
            supervisorName: r['supervisor_name']! as String,
            reason: r['reason']! as String,
          ))
      ..controlled = map(l['controlled'], ControlledRelease.fromSnapshot)
      ..zeroStockRelease = map(l['zero_stock_release'], (z) => (
            supervisorId: z['supervisor_id']! as String,
            supervisorName: z['supervisor_name']! as String,
            minutesOffline: z['minutes_offline'] as int?,
            stockMilli: z['stock_milli'] as int?,
          ))
      ..needsStockRelease = l['needs_stock_release'] == true
      ..sellerId = l['seller_id'] as String?
      ..sellerName = l['seller_name'] as String?
      ..quoteId = l['quote_id'] as String?
      ..checkedMilli = l['checked_milli'] as int?;
    cart.lines.add(line);
  }

  for (final p in (json['payments'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    cart.payments.add(Payment(
      method: method(p['method']),
      formId: p['form_id'] as String?,
      formName: p['form_name'] as String?,
      amountCents: p['amount_cents']! as int,
      cardBrand: p['card_brand'] as String?,
      authorizationCode: p['authorization_code'] as String?,
      agreementId: p['agreement_id'] as String?,
      agreementName: p['agreement_name'] as String?,
      agreementRegistration: p['agreement_registration'] as String?,
      returnId: p['return_id'] as String?,
      returnCode: p['return_code'] as String?,
      creditBalanceCents: p['credit_balance_cents'] as int?,
      installments: p['installments'] == null
          ? null
          : [
              for (final i in (p['installments'] as List).cast<Map<String, dynamic>>())
                ScheduledInstallment(number: i['number']! as int, dueDate: i['due_date']! as String, amountCents: i['amount_cents']! as int),
            ],
      dependentId: p['dependent_id'] as String?,
      dependentName: p['dependent_name'] as String?,
      creditRelease: map(p['credit_release'], (r) => (
            supervisorId: r['supervisor_id']! as String,
            supervisorName: r['supervisor_name']! as String,
            reason: r['reason']! as String,
          )),
      reservationId: p['reservation_id'] as String?,
      receivedCents: p['received_cents'] as int?,
      splitPart: p['split_part'] as int?,
      splitOf: p['split_of'] as int?,
    )..splitClosed = p['split_closed'] == true);
  }
  cart.splitCount = json['split_count'] as int?;
  return (paying: json['paying'] == true && cart.lines.isNotEmpty, missing: missing);
}
