import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/purchase_request_dialog.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'cash_test.dart' show dipirona, operatorId, seeded, supervisorId, synced;
import 'cash_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;
import 'menu_helper.dart';

// Anotação de compra e encomenda de cliente pelo PDV (Ctrl+N): o lançamento vai para a fila de
// envio (funciona sem internet); as pendentes da loja e a entrega precisam de internet.

const customerId = '019a0000-0000-7000-8000-000000000032';
const requestId = '019a0000-0000-7000-8000-0000000000aa';

Map<String, dynamic> pendingOrder({String status = 'arrived'}) => {
  'id': requestId, 'kind': 'customer_order', 'status': status, 'productId': dipirona, 'code': 1, 'name': 'Dipirona 500 mg',
  'quantity': 3, 'customerName': 'Maria Demonstração', 'note': 'liga quando chegar', 'requestedBy': 'Operador Centro',
  'createdAt': '2026-12-07T15:00:00.000Z', 'orderNumber': 12, 'stock': 6, 'canDeliver': true,
};

void main() {
  late LocalDatabase database;
  late PosController controller;
  late List<String> delivered;
  late int syncAsked;
  Map<String, dynamic>? list;
  Object? failure;

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  setUp(() {
    database = seeded();
    // O operador ganha a permissão de lançar; a supervisora fica sem.
    database.applyPage(
      PullPage(format: 3, until: '11', items: [
        PullItem(type: 'user', id: operatorId, data: {
          'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [],
          'permissions': const ['sales.sell', 'purchases.request'], 'limits': const {'cash_withdrawal': 100}, 'pin_hash': base.pin,
        }),
      ]),
      now: synced,
    );
    database.saveCustomer(PullItem(type: 'customer', id: customerId, data: {
      'code': 7, 'person_type': 'individual', 'name': 'Maria Demonstração', 'document': '11144477735',
    }));
    delivered = [];
    syncAsked = 0;
    list = {'waiting': 0, 'ordered': 0, 'toDeliver': 1, 'total': 1, 'requests': [pendingOrder()]};
    failure = null;
    final now = synced.add(const Duration(minutes: 5));
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      clock: () => now,
      onSaleSaved: () => syncAsked += 1,
      fetchPurchaseRequests: (userId) async {
        if (failure != null) throw failure!;
        return list!;
      },
      deliverPurchaseRequest: (id, userId) async {
        if (failure != null) throw failure!;
        delivered.add('$id por $userId');
        (list!['requests'] as List).clear();
        return {'id': id, 'status': 'delivered'};
      },
    );
  });
  tearDown(() => database.close());

  List<Map<String, Object?>> queued() =>
      database.nextOutboxBatch().where((item) => item.kind == 'purchase_request').map((item) => item.payload).toList();
  SaleProduct product() => database.saleProductById(dipirona)!;
  void identify() => controller.cart.customer = const SaleCustomer(id: customerId, name: 'Maria Demonstração', code: 7);

  group('regras do lançamento', () {
    test('sem ninguém no caixa ou sem a permissão, não lança', () async {
      expect(controller.canRequestPurchase, isFalse);
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: false), 'FA002');
      await controller.login('4', '2468');
      expect(controller.operator?.id, supervisorId);
      expect(controller.canRequestPurchase, isFalse);
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: false), 'FA002');
      expect(queued(), isEmpty);
    });

    test('anotação vai para a fila sem quantidade nem cliente, com o recado aparado', () async {
      await controller.login('3', '2468');
      identify();
      expect(controller.canRequestPurchase, isTrue);
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: false, note: '  acabou na prateleira  '), isNull);
      final [item] = queued();
      expect(item, {
        'id': matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')),
        'kind': 'note', 'product_id': dipirona, 'quantity': null, 'customer_id': null, 'note': 'acabou na prateleira', 'user_id': operatorId,
      });
      // Pede a sincronização na hora, como a venda.
      expect(syncAsked, 1);
    });

    test('encomenda leva o cliente da venda e a quantidade; sem cliente ou sem quantidade, não lança', () async {
      await controller.login('3', '2468');
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: true, quantityMilli: 2000), 'FA264');
      identify();
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: true), 'FA258');
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: true, quantityMilli: 0), 'FA258');
      expect(controller.launchPurchaseRequest(product: product(), customerOrder: false, note: 'x' * 301), 'FA258');
      expect(queued(), isEmpty);

      expect(controller.launchPurchaseRequest(product: product(), customerOrder: true, quantityMilli: 2500), isNull);
      final [item] = queued();
      expect(item, containsPair('kind', 'customer_order'));
      expect(item, containsPair('quantity', 2.5));
      expect(item, containsPair('customer_id', customerId));
      expect(item, containsPair('note', null));
    });

    test('o que ainda não subiu aparece com o nome do produto e do cliente; a venda em andamento não muda', () async {
      await controller.login('3', '2468');
      controller.openShift(10000);
      controller.scan('7890000000017');
      identify();
      controller.launchPurchaseRequest(product: product(), customerOrder: false, note: 'recado');
      controller.launchPurchaseRequest(product: product(), customerOrder: true, quantityMilli: 3000);
      final unsent = controller.unsentPurchaseRequests;
      expect(unsent, hasLength(2));
      // A mais nova primeiro.
      expect(unsent.first, (id: unsent.first.id, customerOrder: true, product: 'Dipirona 500 mg', customer: 'Maria Demonstração', quantityMilli: 3000, note: null));
      expect(unsent.last.customerOrder, isFalse);
      expect(unsent.last.note, 'recado');
      expect(controller.cart.lines, hasLength(1));

      // Depois que a central responde, sai da lista de espera.
      final batch = database.nextOutboxBatch();
      database.markSent(batch, [for (final item in batch) PushResult(id: item.id, status: 'applied')], now: synced);
      expect(controller.unsentPurchaseRequests, isEmpty);
    });

    test('pendentes e entrega: sem internet avisam que precisam de conexão; a recusa da central chega como veio', () async {
      await controller.login('3', '2468');
      expect((await controller.loadPurchaseRequests()).data?['total'], 1);
      expect(await controller.deliverRequest(requestId), isNull);
      expect(delivered, ['$requestId por $operatorId']);

      failure = const ApiException('FA001');
      expect((await controller.loadPurchaseRequests()).code, 'FA984');
      expect(await controller.deliverRequest(requestId), 'FA984');
      failure = const ApiException('FA259');
      expect(await controller.deliverRequest(requestId), 'FA259');
      failure = const ApiException('FA002');
      expect((await controller.loadPurchaseRequests()).code, 'FA002');
    });

    test('textos da lista', () {
      expect(purchaseRequestStatusText({'status': 'open'}), 'Aguardando compra');
      expect(purchaseRequestStatusText({'status': 'ordered', 'orderNumber': 12}), 'Pedido feito (nº 12)');
      expect(purchaseRequestStatusText({'status': 'ordered'}), 'Pedido feito');
      expect(purchaseRequestStatusText({'status': 'arrived'}), 'Chegou');
      final created = DateTime.parse('2026-12-07T15:00:00.000Z').toLocal();
      final day = '${created.day.toString().padLeft(2, '0')}/${created.month.toString().padLeft(2, '0')}';
      expect(
        purchaseRequestSummary(pendingOrder()),
        'Encomenda · Chegou · Quantidade 3 · Cliente Maria Demonstração · Estoque 6 · Por Operador Centro · $day',
      );
      expect(
        purchaseRequestSummary({'kind': 'note', 'status': 'open', 'quantity': null, 'customerName': null, 'stock': 0.5, 'requestedBy': null}),
        'Anotação · Aguardando compra · Estoque 0,5',
      );
    });
  });

  group('janela', () {
    Future<void> open(WidgetTester tester, {bool shift = true}) async {
      await tester.runAsync(() => controller.login('3', '2468'));
      if (shift) controller.openShift(10000);
      await tester.binding.setSurfaceSize(const Size(1900, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
    }

    Future<void> ctrlN(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    testWidgets('Ctrl+N abre; anotação só com o teclado: nome, Enter, recado, Enter', (tester) async {
      await open(tester);
      await openMenuOf(tester, 'purchase-request-open');
      expect(find.byKey(const Key('purchase-request-open')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      await ctrlN(tester);
      expect(find.byKey(const Key('purchase-request-dialog')), findsOneWidget);
      expect(findText('1 pendente'), findsOneWidget);
      expect(findText('1 para entregar'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('request-product')), 'dipi');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('request-result-1')), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('request-product-chosen')), findsOneWidget);
      // Anotação não pede quantidade nem cliente.
      expect(find.byKey(const Key('request-quantity')), findsNothing);
      expect(find.byKey(const Key('request-customer')), findsNothing);

      await tester.enterText(find.byKey(const Key('request-note')), 'acabou');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      // O PDV escreve em caixa alta, e o recado sobe assim.
      expect(queued().single, containsPair('note', 'ACABOU'));
      expect(find.byKey(const Key('request-done')), findsOneWidget);
      expect(find.byKey(const Key('request-error')), findsNothing);
      // Fica na fila até subir, e a janela está pronta para o próximo lançamento.
      expect(findText('1 aguardando envio'), findsOneWidget);
      expect(find.byKey(const Key('request-product')), findsOneWidget);
    });

    testWidgets('encomenda: F2 troca o tipo, pede cliente e quantidade, e usa o cliente da venda', (tester) async {
      await open(tester);
      await ctrlN(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('request-quantity')), findsOneWidget);
      expect(findText('Nenhum cliente identificado na venda'), findsOneWidget);

      // Código de barras no campo do produto.
      await tester.enterText(find.byKey(const Key('request-product')), '7890000000017');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('request-product-chosen')), findsOneWidget);

      await tester.tap(find.byKey(const Key('request-launch')));
      await tester.pumpAndSettle();
      expect(findText('Informe a quantidade'), findsOneWidget);
      expect(findText('Identifique o cliente'), findsOneWidget);
      expect(queued(), isEmpty);

      await tester.enterText(find.byKey(const Key('request-quantity')), '2');
      await tester.tap(find.byKey(const Key('request-launch')));
      await tester.pumpAndSettle();
      expect(findTextContaining('A encomenda precisa de um cliente.'), findsOneWidget);
      expect(queued(), isEmpty);

      identify();
      await tester.tap(find.byKey(const Key('request-launch')));
      await tester.pumpAndSettle();
      expect(queued().single, allOf(containsPair('kind', 'customer_order'), containsPair('quantity', 2.0), containsPair('customer_id', customerId)));
      expect(find.byKey(const Key('request-error')), findsNothing);
    });

    testWidgets('pendentes da loja: mostra a situação e marca a encomenda como entregue', (tester) async {
      await open(tester);
      await ctrlN(tester);
      expect(find.byKey(const Key('request-row-$requestId')), findsOneWidget);
      expect(findTextContaining('Pedido feito'), findsNothing);
      expect(findTextContaining('Encomenda · Chegou · Quantidade 3 · Cliente Maria Demonstração'), findsOneWidget);
      expect(findTextContaining('Recado: liga quando chegar'), findsOneWidget);

      await tester.tap(find.byKey(const Key('request-deliver-$requestId')));
      await tester.pumpAndSettle();
      expect(delivered, ['$requestId por $operatorId']);
      expect(find.byKey(const Key('request-row-$requestId')), findsNothing);
      expect(find.byKey(const Key('request-empty')), findsOneWidget);
      expect(findTextContaining('Encomenda entregue ao cliente'), findsOneWidget);
    });

    testWidgets('sem internet: a lista avisa, mas o lançamento continua funcionando', (tester) async {
      failure = const ApiException('FA001');
      await open(tester);
      await ctrlN(tester);
      expect(find.byKey(const Key('request-list-error')), findsOneWidget);
      expect(findTextContaining('A consulta precisa de internet.'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('request-product')), '7890000000017');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('request-launch')));
      await tester.pumpAndSettle();
      expect(queued(), hasLength(1));
      expect(find.byKey(const Key('request-done')), findsOneWidget);
    });

    testWidgets('produto destacado na busca da venda e nas informações do produto: abre já escolhido', (tester) async {
      await open(tester);
      await tester.enterText(find.byKey(const Key('scan-field')), 'dipi');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('info-result-1')), findsOneWidget);
      await ctrlN(tester);
      expect(find.byKey(const Key('request-product-chosen')), findsOneWidget);
      await tester.tap(find.byKey(const Key('purchase-request-close')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('info-result-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('product-info-request')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('purchase-request-dialog')), findsOneWidget);
      expect(find.byKey(const Key('request-product-chosen')), findsOneWidget);
    });

    testWidgets('sem a permissão, nem botão nem atalho', (tester) async {
      await tester.runAsync(() => controller.login('4', '2468'));
      controller.openShift(10000);
      await tester.binding.setSurfaceSize(const Size(1900, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('purchase-request-open')), findsNothing);
      await ctrlN(tester);
      expect(find.byKey(const Key('purchase-request-dialog')), findsNothing);
    });
  });
}
