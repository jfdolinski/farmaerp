import 'dart:convert';

import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/cart_snapshot.dart';
import 'package:farmaerp_pdv/pos/controlled.dart';
import 'package:farmaerp_pdv/pos/credit_engine.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'discard_test.dart' as base show clerkId, dipirona, pin, seeded, synced;
import 'pos_test.dart' show FakePrinter, hashFor;

// A venda em andamento não se perde: fechar no X, reiniciar ou cair a energia; ela volta como estava
// e só sai da tela concluída ou cancelada (com a permissão).

void main() {
  late LocalDatabase database;
  final now = base.synced.add(const Duration(minutes: 5));

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });
  setUp(() => database = base.seeded('cashier'));
  tearDown(() => database.close());

  /// O caixa abrindo de novo com o mesmo banco local (a janela fechada, o computador reiniciado).
  PosController open() => PosController(
    database: database,
    auth: PosAuth(database: database, clock: () => now),
    printer: () => FakePrinter(),
    terminalNumber: () => 1,
    clock: () => now,
  );

  Future<PosController> withItems() async {
    final controller = open();
    await controller.login('3', '2468');
    controller.openShift(0);
    await controller.identifySeller('6');
    controller.scan('7890000000017');
    controller.scan('7890000000017');
    return controller;
  }

  test('fechar ou reiniciar: a venda volta como estava, com o pagamento lançado; sair do caixa não perde a venda', () async {
    final first = await withItems();
    first.cart.lines.single.setDiscount(80);
    expect(first.setDelivery(address: 'Rua das Flores, 10', contactName: 'Maria', phone: '41999990000'), isTrue);
    first.startPayment();
    first.addPayment(Payment(method: PaymentMethod.cash, amountCents: 1000));
    expect(database.openCart, isNotNull);
    first.logout();
    expect(database.openCart, isNotNull);

    final again = open();
    expect(again.info, 'Venda em andamento recuperada.');
    final line = again.cart.lines.single;
    expect([line.product.id, line.quantityMilli, line.unitPriceCents, line.manualDiscountCents], [base.dipirona, 2000, 1290, 80]);
    expect(again.cart.seller?.id, base.clerkId);
    expect([again.cart.delivery?.address, again.cart.delivery?.contactName, again.cart.delivery?.phone], ['Rua das Flores, 10', 'Maria', '41999990000']);
    expect(again.cart.payments.map((p) => [p.method, p.amountCents]), [[PaymentMethod.cash, 1000]]);
    expect(again.paying, isTrue);
    expect(again.cart.totalCents, 2500);

    // Outro operador entra e conclui: a venda guardada sai do banco.
    await again.login('3', '2468');
    again.addPayment(Payment(method: PaymentMethod.cash, amountCents: 1500));
    await again.finish();
    expect(again.notice, isNull);
    expect(database.openCart, isNull);
    expect(open().cart.isEmpty, isTrue);
  });

  test('só sai cancelada com a permissão; fechar o caixa com venda em andamento recusa', () async {
    final controller = await withItems();
    expect(await controller.closeShift({'cash': 0}), isFalse);
    expect(controller.notice?.reference, 'Código FA998');
    expect(await controller.discardCart(), isFalse);
    expect(database.openCart, isNotNull);
    expect(await controller.discardCart(supervisorCode: '2', supervisorPin: '2468'), isTrue);
    expect(database.openCart, isNull);
    expect(open().cart.isEmpty, isTrue);
  });

  test('ida e volta com tudo: controlado com receita e lote, PBM, liberações, orçamento, crediário e entrega', () {
    final product = database.saleProductById(base.dipirona)!;
    final cart = Cart()
      ..coupon = 'NATAL10'
      ..quoteId = 'q1'
      ..quoteCode = 'O1-000004'
      ..orderNote = 'Pedido do Flow'
      ..fiscalModel = '55'
      ..pbm = (PbmSale(authorizationId: 'a1', programName: 'Programa', beneficiaryMasked: '********901', externalId: 'X9')..confirmedSaleId = 's1')
      ..delivery = SaleDelivery(address: 'Rua A, 10', mode: 'scheduled', scheduledFor: DateTime.utc(2026, 12, 1, 15), feeCents: 750,
          feeSource: 'flow', onDelivery: true, planned: const [(method: PaymentMethod.pix, cents: 2000)], changeForCents: null);
    cart.lines.add(CartLine(product: product, quantityMilli: 1500, unitPriceCents: 1290)
      ..deliveryFee = false
      ..setDiscount(100)
      ..pbm = const PbmLine(quantityMilli: 1000, listPriceCents: 1290, pbmPriceCents: 990)
      ..release = (supervisorId: 's', supervisorName: 'Gerente', reason: 'Cliente antigo')
      ..controlled = ControlledRelease.fromSnapshot({
        'id': 'c1', 'pharmacist_id': 'f1', 'pharmacist_name': 'Farmacêutica',
        'batch': {'id': 'b1', 'number': 'L1', 'expires_on': '2027-01-31', 'available': 5000},
        'form': {'type': 'notification_b', 'number': 'SP-1', 'date': '2026-11-25T00:00:00.000', 'prescriber_name': 'Dra. Ana',
                 'prescriber_council': 'CRM', 'prescriber_number': '123', 'prescriber_state': 'PR', 'buyer_name': 'Comprador',
                 'buyer_document_type': 'rg', 'buyer_document': '1234567', 'buyer_issuer': 'SSP', 'buyer_state': 'PR',
                 'patient_name': '', 'patient_age': 40, 'patient_sex': 'F'},
      })
      ..zeroStockRelease = (supervisorId: 's', supervisorName: 'Gerente', minutesOffline: 45, stockMilli: -1000)
      ..needsStockRelease = false
      ..sellerId = base.clerkId
      ..sellerName = 'Balconista Ana'
      ..quoteId = 'q1');
    cart.payments.add(Payment(
      method: PaymentMethod.storeCredit, amountCents: 1000, dependentId: 'd1', dependentName: 'Filho',
      installments: const [ScheduledInstallment(number: 1, dueDate: '2027-01-10', amountCents: 1000)],
      creditRelease: (supervisorId: 's', supervisorName: 'Gerente', reason: 'Acima do limite'),
    ));
    cart.payments.add(Payment(method: PaymentMethod.creditCard, amountCents: 500, cardBrand: 'visa', authorizationCode: '123456'));
    final first = cartSnapshot(cart, paying: true);
    final restored = Cart();
    final result = restoreCartSnapshot(jsonDecode(jsonEncode(first)) as Map<String, dynamic>, restored, database);
    expect(result, (paying: true, missing: 0));
    expect(jsonEncode(cartSnapshot(restored, paying: true)), jsonEncode(first));
    expect(restored.lines.single.controlled!.toJson(), cart.lines.single.controlled!.toJson());
  });

  test('produto que saiu do caixa fica de fora; guardada que não se lê não trava o caixa', () async {
    final controller = await withItems();
    final saved = database.openCart!;
    final lines = [...(saved['lines'] as List), {...(saved['lines'] as List).first as Map, 'product_id': '019a0000-0000-7000-8000-0000000000ff'}];
    database.saveOpenCart(jsonEncode({...saved, 'lines': lines}), now: now);
    final again = open();
    expect(again.cart.lines, hasLength(1));
    expect(again.info, contains('1 item(ns) não estão mais neste caixa'));
    controller.cart.clear();

    database.saveOpenCart('{"lines": [{"product_id": 7}]}', now: now);
    final broken = open();
    expect(broken.cart.isEmpty, isTrue);
    expect(database.openCart, isNull);
  });
}
