import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'pos_test.dart' show FakePrinter, hashFor;

/// Margem mínima da venda no caixa: trava no fechamento, liberação de outra pessoa com a permissão
/// e a liberação subindo com a venda. O operador não vê custo nem margem.

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const managerId = '019a0000-0000-7000-8000-00000000000d';
const clerkId = '019a0000-0000-7000-8000-00000000000e';
const dipirona = '019a0000-0000-7000-8000-000000000027';
const shampoo = '019a0000-0000-7000-8000-000000000028';

final synced = DateTime.utc(2026, 12, 4, 13);
late String pin;

PullItem user(String id, int code, String name, {List<String> extra = const []}) => PullItem(type: 'user', id: id, data: {
  'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': ['sales.sell', ...extra],
  'limits': const <String, Object?>{}, 'pin_hash': pin,
});

PullItem product(String id, int code, String name, String barcode, {num? cost}) => PullItem(type: 'product', id: id, data: {
  'code': code, 'name': name, 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': false,
  'average_cost': cost,
  'barcodes': [
    {'id': id.replaceFirst('-7000-', '-7001-'), 'code': barcode, 'is_primary': true, 'fraction_quantity': null},
  ],
  'taxes': const [],
});

/// Loja com a dipirona custando R$ 7 (margem de 30% no preço de R$ 10) e um produto sem custo.
LocalDatabase seeded({num? minMargin, bool release = true}) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 6, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'fixed_seller_id': operatorId,
        'min_margin_percent': minMargin,
        'min_margin_release': release,
      }),
      user(operatorId, 3, 'Operador Centro'),
      user(managerId, 2, 'Gerente Centro', extra: const ['sales.margin_release']),
      user(clerkId, 4, 'Balconista Centro'),
      product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', cost: 7),
      product(shampoo, 2, 'Shampoo', '7890000000024'),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: shampoo, data: {'quantity': 50, 'batches': []}),
    ]),
    now: synced,
  );
  return database;
}

void main() {
  // Com as animações ligadas, como o padrão do sistema (o flutter_test_config.dart desliga): o painel da
  // margem fica conferido do jeito que já era.
  setUp(() => TestWidgetsFlutterBinding.instance.platformDispatcher.clearAccessibilityFeaturesTestValue());
  late LocalDatabase database;
  late PosController controller;
  final now = synced.add(const Duration(minutes: 5));

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  void start({num? minMargin, bool release = true}) {
    database = seeded(minMargin: minMargin, release: release);
    final printer = FakePrinter();
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      clock: () => now,
    );
  }

  tearDown(() => database.close());

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
  List<Map<String, Object?>> sales() =>
      database.nextOutboxBatch().where((item) => item.kind == 'sale').map((item) => item.payload).toList();

  /// Vende os códigos lidos e paga em dinheiro; a venda fecha (ou trava) no finish.
  Future<void> sell(List<String> barcodes) async {
    if (controller.operator == null) {
      await controller.login('3', '2468');
      controller.openShift(10000);
    }
    for (final barcode in barcodes) {
      controller.scan(barcode);
    }
    controller.startPayment();
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.totalCents));
    await controller.finish();
  }

  test('desligada (como a loja nasce): a venda fecha sem conferir margem', () async {
    start();
    expect(database.minMarginBp, isNull);
    await sell(['7890000000017']);
    expect(controller.lastSale, isNotNull);
    expect(sales().single.containsKey('margin_release'), isFalse);
  });

  test('ligada: no mínimo ou acima a venda fecha; o item sem custo fica fora da conta', () async {
    start(minMargin: 30);
    expect(database.minMarginBp, 3000);
    await sell(['7890000000017', '7890000000024']);
    expect(noticeCode(), isNull);
    expect(sales().single.containsKey('margin_release'), isFalse);
    // Só produto sem custo: não há margem para medir.
    await sell(['7890000000024']);
    expect(sales(), hasLength(2));
  });

  test('abaixo do mínimo: trava no fechamento e só outra pessoa com a permissão libera', () async {
    start(minMargin: 35);
    await sell(['7890000000017']);
    expect(noticeCode(), 'FA557');
    expect(controller.marginBlocked, isTrue);
    expect(controller.lastSale, isNull);
    expect(sales(), isEmpty);

    // O próprio operador, quem não tem a permissão e PIN errado não liberam.
    await controller.releaseMargin('3', '2468');
    expect(noticeCode(), isIn(['FA757', 'FA982']));
    await controller.releaseMargin('4', '2468');
    expect(noticeCode(), 'FA757');
    await controller.releaseMargin('2', '0000');
    expect(controller.marginBlocked, isTrue);
    expect(sales(), isEmpty);

    await controller.releaseMargin('2', '2468');
    expect(controller.marginBlocked, isFalse);
    expect(controller.lastSale, isNotNull);
    expect(sales().single['margin_release'], {'supervisor_id': managerId});
    // A liberação não fica para a venda seguinte.
    await sell(['7890000000017']);
    expect(noticeCode(), 'FA557');
    expect(sales(), hasLength(1));
  });

  test('rever a venda fecha o painel; com a margem de volta ao mínimo a venda fecha sem liberação', () async {
    start(minMargin: 35);
    await sell(['7890000000017']);
    expect(controller.marginBlocked, isTrue);
    controller.cancelMarginRelease();
    expect(controller.marginBlocked, isFalse);
    expect(controller.notice, isNull);
    // Um item sem custo não muda a conta: continua travada.
    controller.backToItems();
    await sell(['7890000000024']);
    expect(noticeCode(), 'FA557');
    expect(sales(), isEmpty);
  });

  test('loja que não aceita liberação: avisa e não abre o painel', () async {
    start(minMargin: 35, release: false);
    await sell(['7890000000017']);
    expect(noticeCode(), 'FA558');
    expect(controller.marginBlocked, isFalse);
    await controller.releaseMargin('2', '2468');
    expect(sales(), isEmpty);
  });

  testWidgets('tela: o painel pede código e PIN e não mostra custo nem margem', (tester) async {
    start(minMargin: 35);
    await tester.runAsync(() => sell(['7890000000017']));
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pump();
    expect(find.byKey(const Key('margin-panel')), findsOneWidget);
    // O aviso aparece uma vez só (em cima, acima dos itens); o painel não repete o texto.
    expect(findText('Esta venda está abaixo da margem mínima da loja.'), findsOneWidget);
    expect(find.textContaining('7,00'), findsNothing);
    expect(find.textContaining('30%'), findsNothing);
    await tester.enterText(find.byKey(const Key('margin-code')), '2');
    await tester.enterText(find.byKey(const Key('margin-pin')), '2468');
    await tester.ensureVisible(find.byKey(const Key('margin-approve')));
    await tester.pump();
    // Enter no PIN leva o foco ao Liberar; outro Enter libera.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byKey(const Key('margin-approve'))).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('margin-panel')), findsNothing);
    expect(sales().single['margin_release'], {'supervisor_id': managerId});
    await tester.binding.setSurfaceSize(null);
  });
}
