import 'dart:convert';

import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/cart_snapshot.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Conferência do orçamento puxado no caixa: leitura confere, leitura a mais avisa, produto fora do
// orçamento entra, quantidade digitada e reinício ficam na auditoria, finalizar sem conferir pede
// a liberação. E devolver o orçamento para a lista.
const releaserId = '019a0000-0000-7000-8000-0000000000c7';

void main() {
  late FakeApi api;
  late LocalDatabase database;
  late DateTime now;
  late PosController controller;

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  setUp(() {
    api = FakeApi();
    database = base.seeded();
    database.applyPage(
      PullPage(format: 3, until: '11', items: [
        base.user(releaserId, 8, 'Gerente Conferência', const ['sales.sell', 'pdv.checkout_release'], const {'sale_discount': 5}),
      ]),
      now: base.synced,
    );
    now = base.synced.add(const Duration(minutes: 5));
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
      openQuotes: () => api.openQuotes(accessToken: 't'),
      findQuote: (key) => api.quote(accessToken: 't', key: key),
      clock: () => now,
    );
  });
  tearDown(() => database.close());

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');

  // Dipirona 2, taxa de entrega 1 (serviço: não é conferida).
  Future<void> pulled({List<Map<String, dynamic>>? items}) async {
    await controller.login('3', '2468');
    controller.openShift(0);
    api.quoteResponse['O1-000004'] = base.quoteData(items: items ??
        [
          {'line': 1, 'product_id': base.dipirona, 'quantity': 2, 'unit_price': 10, 'discount': 0, 'total': 20, 'release': null},
          {'line': 2, 'product_id': base.deliveryFee, 'quantity': 1, 'unit_price': 6, 'discount': 0, 'total': 6, 'release': null},
        ]);
    expect(await controller.loadQuote('O1-000004'), isTrue);
  }

  Map<String, dynamic> checkoutSent() => database.nextOutboxBatch().lastWhere((item) => item.kind == 'sale_checkout').payload;

  test('ao puxar, os itens do orçamento esperam a conferência; serviço e taxa de entrega não', () async {
    await pulled();
    expect(controller.cart.checkout, isTrue);
    expect(controller.cart.lines.map((line) => line.checkedMilli).toList(), [0, null]);
    expect(controller.info, contains('Confira os itens pela leitura do código de barras.'));
    expect(controller.cart.checkoutProgress, (checked: 0, expected: 2000));
    // Só a taxa: nada a conferir.
    controller.returnQuote();
    api.quoteResponse['O1-000004'] = base.quoteData(items: [
      {'line': 1, 'product_id': base.deliveryFee, 'quantity': 1, 'unit_price': 6, 'discount': 0, 'total': 6, 'release': null},
    ]);
    expect(await controller.loadQuote('O1-000004'), isTrue);
    expect(controller.cart.checkout, isFalse);
    expect(controller.info, isNot(contains('Confira')));
  });

  test('leitura confere; a mais só avisa; fora do orçamento entra; o pagamento espera a conferência', () async {
    await pulled();
    controller.startPayment();
    expect([noticeCode(), controller.paying], ['FA711', false]);
    controller.scan('7890000000017');
    expect(controller.cart.lines.first.checkedMilli, 1000);
    expect(controller.info, 'Conferido: Dipirona 500 mg (1 de 2).');
    // Pelo nome, o produto do orçamento não conta.
    controller.add(database.saleProductById(base.dipirona)!);
    expect(noticeCode(), 'FA714');
    controller.scan('7890000000017');
    expect(controller.cart.checkoutPending, isEmpty);
    expect(controller.cart.checkoutProgress, (checked: 2000, expected: 2000));
    // Uma leitura a mais: avisa e não acrescenta.
    controller.scan('7890000000017');
    expect(noticeCode(), 'FA712');
    expect(controller.cart.lines.map((line) => line.quantityMilli).toList(), [2000, 1000]);
    // Produto fora do orçamento entra na venda e vai para a auditoria (sem precisar de conferência).
    controller.scan('7890000000024');
    expect(controller.notice, isNull);
    // O soro está sem estoque: o gerente libera, e ele entra.
    expect(controller.pendingZeroStock, isNotNull);
    await controller.approveZeroStock('2', '2468');
    expect(controller.cart.lines.last.product.id, base.soro);
    expect(controller.cart.lines.last.checkedMilli, isNull);
    // Mais um no item do orçamento: precisa conferir o que foi acrescentado.
    controller.setQuantity(controller.cart.lines.first, 3000);
    controller.startPayment();
    expect(noticeCode(), 'FA711');
    controller.scan('7890000000017');
    controller.startPayment();
    expect(controller.paying, isTrue);
    controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
    await controller.finish();
    expect(controller.notice, isNull);
    final batch = database.nextOutboxBatch();
    final sale = batch.lastWhere((item) => item.kind == 'sale');
    final sent = checkoutSent();
    expect(batch.indexOf(batch.lastWhere((item) => item.kind == 'sale_checkout')), greaterThan(batch.indexOf(sale)));
    expect(sent['sale_id'], sale.payload['id']);
    final events = (sent['events'] as List).cast<Map<String, dynamic>>();
    expect(events.map((e) => [e['kind'], e['product_id'], e['quantity'], e['user_id']]).toList(), [
      ['added', base.soro, '1.000', base.operatorId],
      ['complete', null, null, base.operatorId],
    ]);
    expect(events.every((e) => RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$').hasMatch(e['at'] as String)), isTrue);
    expect(controller.cart.checkout, isFalse);
  });

  test('conferir quantidade: vale como várias leituras, não passa do orçamento e fica na auditoria', () async {
    await pulled(items: [
      {'line': 1, 'product_id': base.dipirona, 'quantity': 24, 'unit_price': 10, 'discount': 0, 'total': 240, 'release': null},
    ]);
    expect(controller.checkoutQuantity('7890000000017', 0), isFalse);
    expect(noticeCode(), 'FA975');
    expect(controller.checkoutQuantity('999', 2), isFalse);
    expect(noticeCode(), 'FA970');
    expect(controller.checkoutQuantity('7890000000017', 25), isFalse);
    expect(noticeCode(), 'FA713');
    expect(controller.cart.lines.single.checkedMilli, 0);
    // Pelo código do produto também.
    expect(controller.checkoutQuantity('1', 20), isTrue);
    expect(controller.cart.lines.single.checkedMilli, 20000);
    expect(controller.info, 'Conferido: Dipirona 500 mg (20 de 24).');
    expect(controller.checkoutQuantity('7890000000017', 4), isTrue);
    expect(controller.cart.checkoutPending, isEmpty);
    // Fora do orçamento: entra com a quantidade.
    expect(controller.checkoutQuantity('7890000000024', 3), isTrue);
    await controller.approveZeroStock('2', '2468');
    expect([controller.cart.lines.last.product.id, controller.cart.lines.last.quantityMilli], [base.soro, 3000]);
    expect(controller.cart.checkoutEvents.map((e) => [e['kind'], e['quantity']]).toList(), [
      ['quantity', '20.000'],
      ['quantity', '4.000'],
      ['added', '3.000'],
    ]);
  });

  test('reiniciar volta tudo a conferir e desfaz a liberação; a liberação pede quem tem a permissão', () async {
    await pulled();
    controller.scan('7890000000017');
    controller.resetCheckout();
    expect(controller.cart.lines.first.checkedMilli, 0);
    expect(controller.info, 'Conferência reiniciada: passe de novo os itens do orçamento.');
    // O operador não tem a permissão.
    expect(await controller.releaseCheckout('3', '2468'), isFalse);
    expect(noticeCode(), 'FA757');
    expect(await controller.releaseCheckout('8', '2468'), isTrue);
    expect(controller.cart.checkoutRelease?.supervisorName, 'Gerente Conferência');
    expect(controller.checkoutBlocks, isFalse);
    // Reiniciar depois da liberação: precisa liberar de novo.
    controller.resetCheckout();
    expect([controller.cart.checkoutRelease, controller.checkoutBlocks], [null, true]);
    expect(await controller.releaseCheckout('8', '2468'), isTrue);
    controller.startPayment();
    expect(controller.paying, isTrue);
    controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
    await controller.finish();
    final events = (checkoutSent()['events'] as List).cast<Map<String, dynamic>>();
    expect(events.map((e) => [e['kind'], e['user_id']]).toList(), [
      ['reset', base.operatorId],
      ['reset', base.operatorId],
      ['release', releaserId],
    ]);
  });

  test('a conferência continua depois de o caixa reabrir', () async {
    await pulled();
    controller.scan('7890000000017');
    controller.resetCheckout();
    controller.scan('7890000000017');
    final restored = Cart();
    final json = jsonDecode(jsonEncode(cartSnapshot(controller.cart, paying: false))) as Map<String, dynamic>;
    restoreCartSnapshot(json, restored, database);
    expect(restored.checkout, isTrue);
    expect(restored.lines.map((line) => line.checkedMilli).toList(), [1000, null]);
    expect(restored.checkoutEvents.map((e) => e['kind']).toList(), ['reset']);
  });

  test('devolver o orçamento para a lista: a tela fica limpa, sem cancelamento de venda', () async {
    await pulled();
    controller.scan('7890000000017');
    expect(controller.canReturnQuote, isTrue);
    controller.returnQuote();
    expect([controller.cart.isEmpty, controller.cart.quoteId, controller.cart.checkout], [true, null, false]);
    expect(controller.info, 'Orçamento O1-000004 devolvido para a lista.');
    expect(database.nextOutboxBatch().where((item) => item.kind == 'cart_discard'), isEmpty);
    expect(controller.canReturnQuote, isFalse);
    // Pode puxar de novo.
    expect(await controller.loadQuote('O1-000004'), isTrue);
    expect(controller.cart.lines.first.checkedMilli, 0);
  });

  testWidgets('tela: faixa da conferência, Ctrl+Q, Ctrl+R, liberação e devolver o orçamento', (tester) async {
    await tester.runAsync(pulled);
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('checkout-bar')), findsOneWidget);
    expect(find.textContaining('0 DE 2'), findsOneWidget);
    expect(find.byKey(const Key('checkout-release-open')), findsOneWidget);
    // Ctrl+Q abre a quantidade; confere os dois.
    await tester.tap(find.byKey(const Key('scan-field')));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('checkout-quantity-dialog')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('checkout-quantity')), '2');
    await tester.enterText(find.byKey(const Key('checkout-code')), '7890000000017');
    await tester.tap(find.byKey(const Key('checkout-quantity-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('checkout-quantity-dialog')), findsNothing);
    expect(find.byKey(const Key('checkout-release-open')), findsNothing);
    expect(find.textContaining('CONFERIDO'), findsWidgets);
    // Ctrl+R reinicia.
    await tester.tap(find.byKey(const Key('scan-field')));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(controller.cart.lines.first.checkedMilli, 0);
    // Liberação pela janela.
    await tester.tap(find.byKey(const Key('checkout-release-open')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('release-code')), '8');
    await tester.enterText(find.byKey(const Key('release-pin')), '2468');
    await tester.tap(find.byKey(const Key('release-confirm')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(controller.cart.checkoutRelease?.supervisorId, releaserId);
    expect(find.byKey(const Key('checkout-release-open')), findsNothing);
    // Devolver o orçamento.
    await tester.tap(find.byKey(const Key('quote-return')));
    await tester.pumpAndSettle();
    expect(controller.cart.isEmpty, isTrue);
    expect(find.byKey(const Key('checkout-bar')), findsNothing);
    expect(find.byKey(const Key('quote-return')), findsNothing);
  });
}
