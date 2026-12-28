import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/quantity_offer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'discounts_test.dart' show branchId, dipirona, operatorId, product, rule, soro;
import 'pos_test.dart' show FakePrinter, hashFor;

/// Faixa do desconto por quantidade: ao lançar o produto, diz o que falta para ganhar ou que já vale.

const otherBranch = '019a0000-0000-7000-8000-000000000006';
final now = DateTime.utc(2026, 12, 28, 13);
late String pin;

LocalDatabase seeded(List<Map<String, dynamic>> rules, {String profile = 'cashier'}) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 4, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'fixed_seller_id': operatorId,
        'terminal_profile': profile,
      }),
      PullItem(type: 'user', id: operatorId, data: {
        'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [],
        'permissions': const ['sales.sell', 'pdv.sale_item_remove', 'pdv.sale_item_reduce'],
        'limits': const <String, Object?>{}, 'pin_hash': pin,
      }),
      product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', 10, {'id': dipirona, 'manufacturer_id': 'M1'}),
      product(soro, 2, 'Soro Fisiológico', '7890000000024', 5, {'id': soro, 'manufacturer_id': 'M2'}),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: soro, data: {'quantity': 50, 'batches': []}),
      for (final item in rules) PullItem(type: 'discount_rule', id: item['id'] as String, data: item),
    ]),
    now: now,
  );
  return database;
}

Map<String, dynamic> buyPay(int n, int buy, int pay, [Map<String, dynamic> extra = const {}]) => rule(
  '019b0000-0000-7000-8000-00000000000$n', 'Leve $buy',
  {'kind': 'buy_x_pay_y', 'buy_quantity': buy, 'pay_quantity': pay, 'level': 'manufacturer', 'target_id': 'M1', 'stacking': 'exclusive', ...extra},
);

Map<String, dynamic> progressive(int n, num percent, int from) => rule(
  '019b0000-0000-7000-8000-00000000000$n', 'Progressivo $n',
  {'kind': 'quantity', 'percent': percent, 'min_quantity': from, 'level': 'product', 'target_id': dipirona, 'stacking': 'exclusive'},
);

void main() {
  setUpAll(() async => pin = await hashFor('2468'));

  Future<PosController> open(List<Map<String, dynamic>> rules, {String profile = 'cashier'}) async {
    final database = seeded(rules, profile: profile);
    addTearDown(database.close);
    final printer = FakePrinter();
    final controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      clock: () => now,
    );
    if (!controller.quoteMode) {
      await controller.login('3', '2468');
      controller.openShift(0);
    }
    return controller;
  }

  test('Leve X, pague Y: o que falta muda com a quantidade, e avisa quando aplica', () async {
    final controller = await open([buyPay(1, 3, 2)]);
    expect(controller.quantityOffer, isNull);
    controller.scan('7890000000017');
    expect(controller.quantityOffer, 'LEVE 3, PAGUE 2: FALTAM 2 UNIDADES');
    controller.scan('7890000000017');
    expect(controller.quantityOffer, 'LEVE 3, PAGUE 2: FALTA 1 UNIDADE');
    controller.scan('7890000000017');
    expect(controller.quantityOffer, 'LEVE 3, PAGUE 2: DESCONTO APLICADO');
    expect(controller.cart.discountCents, 1000);

    // Outro produto, sem a oferta: a faixa sai. Mexer na quantidade do primeiro traz de volta.
    controller.scan('7890000000024');
    expect(controller.quantityOffer, isNull);
    controller.setQuantity(controller.cart.lines.first, 4000);
    expect(controller.quantityOffer, 'LEVE 3, PAGUE 2: DESCONTO APLICADO');
    controller.remove(controller.cart.lines.first);
    expect(controller.quantityOffer, isNull);
  });

  test('progressivo: mostra o que já vale e o próximo a alcançar', () async {
    final controller = await open([progressive(1, 7.5, 2), progressive(2, 20, 4)]);
    controller.scan('7890000000017');
    expect(controller.quantityOffer, '7,5% A PARTIR DA 2ª UNIDADE: FALTA 1 UNIDADE');
    controller.setQuantity(controller.cart.lines.single, 2000);
    expect(controller.quantityOffer,
        '7,5% A PARTIR DA 2ª UNIDADE: DESCONTO APLICADO · 20% A PARTIR DA 4ª UNIDADE: FALTAM 2 UNIDADES');
  });

  test('alcançado, mas com outro desconto maior valendo no lugar', () async {
    final controller = await open([
      buyPay(1, 3, 2),
      rule('019b0000-0000-7000-8000-000000000002', 'Metade', {'percent': 50, 'stacking': 'exclusive'}),
    ]);
    controller.scan('7890000000017');
    controller.setQuantity(controller.cart.lines.single, 3000);
    expect(controller.quantityOffer, 'LEVE 3, PAGUE 2: VALE OUTRO DESCONTO MAIOR');
  });

  test('oferta de outra filial, vencida, de outro produto ou de outro tipo não aparece', () async {
    final controller = await open([
      buyPay(1, 3, 2, {'branch_id': otherBranch}),
      buyPay(2, 3, 2, {'valid_to': '2026-12-28T03:00:00Z'}),
      buyPay(3, 3, 2, {'target_id': 'M2'}),
      rule('019b0000-0000-7000-8000-000000000004', 'Fixo', {'percent': 5}),
    ]);
    controller.scan('7890000000017');
    expect(controller.quantityOffer, isNull);
  });

  for (final profile in ['cashier', 'self_service', 'quote']) {
    testWidgets('a faixa na tela ($profile): branco no preto, uma linha, na largura toda', (tester) async {
      final controller = (await tester.runAsync(() => open([buyPay(1, 3, 2)], profile: profile)))!;
      await tester.binding.setSurfaceSize(const Size(1366, 768));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      expect(find.byKey(const Key('quantity-offer')), findsNothing);
      controller.scan('7890000000017');
      await tester.pumpAndSettle();
      final strip = tester.getRect(find.byKey(const Key('quantity-offer')));
      final text = find.byKey(const Key('quantity-offer-text'));
      final shown = tester.getRect(text);
      expect(tester.widget<Text>(text).data, 'LEVE 3, PAGUE 2: FALTAM 2 UNIDADES');
      expect(tester.widget<Text>(text).style!.color, Colors.white);
      expect(strip.width, closeTo(tester.getSize(find.byKey(const Key('scan-field'))).width, 1));
      // Ocupa a faixa: encosta na largura ou na altura, sem passar dela.
      expect(shown.width, lessThanOrEqualTo(strip.width));
      expect(shown.width > strip.width - 32 || shown.height > QuantityOfferStrip.maxHeight - 16, isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}
