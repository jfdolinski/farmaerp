import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/remote_release.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'controlled_test.dart' as rx;
import 'discard_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Excluir item e diminuir a quantidade na venda em andamento: uma permissão por ação e por tela
// (caixa e autoatendimento), com a liberação do supervisor e o registro para a central.

const allowedId = '019a0000-0000-7000-8000-0000000000a1';
const bossId = '019a0000-0000-7000-8000-0000000000a2';
const cashier = ['pdv.sale_item_remove', 'pdv.sale_item_reduce'];
const selfService = ['pdv.self_service_item_remove', 'pdv.self_service_item_reduce'];

void main() {
  late LocalDatabase database;
  late PosController controller;
  final now = base.synced.add(const Duration(minutes: 5));

  setUpAll(() async {
    base.pin = await hashFor('2468');
    rx.pin = base.pin;
  });
  tearDown(() => database.close());

  /// Operador 3: sem permissão. 21: só as do caixa. 22: todas.
  Future<void> start(String profile, {String login = '3', int items = 3, Future<Object?> Function(String, Map<String, Object?>?)? call}) async {
    database = base.seeded(profile);
    database.applyPage(PullPage(format: 3, until: '11', items: [
      base.user(allowedId, 21, 'Caixa Liberado', const ['sales.sell', ...cashier]),
      base.user(bossId, 22, 'Chefe', const ['sales.sell', ...cashier, ...selfService]),
    ]), now: now);
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => FakePrinter(),
      terminalNumber: () => 1,
      clock: () => now,
      releaseCall: call,
    );
    if (profile != 'quote') {
      await controller.login(login, '2468');
      controller.openShift(0);
    }
    await controller.identifySeller('6');
    for (var index = 0; index < items; index += 1) {
      controller.scan('7890000000017');
    }
  }

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
  List<Map<String, dynamic>> changes() =>
      database.nextOutboxBatch().where((item) => item.kind == 'item_change').map((item) => item.payload).toList();

  Future<void> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pumpAndSettle();
  }

  Future<void> release(WidgetTester tester, String code) async {
    await tester.enterText(find.byKey(const Key('release-code')), code);
    await tester.enterText(find.byKey(const Key('release-pin')), '2468');
    await tester.tap(find.byKey(const Key('release-confirm')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();
  }

  test('quem tem a permissão tira e diminui sozinho; cada mudança sobe para a central', () async {
    await start('cashier', login: '21');
    final line = controller.cart.lines.single;
    controller.setQuantity(line, 2000);
    controller.setQuantity(line, 4000);
    controller.remove(line);
    expect(controller.cart.isEmpty, isTrue);
    final sent = changes();
    // Aumentar não é registrado.
    expect(sent, hasLength(2));
    expect(sent.first, {
      'id': sent.first['id'], 'screen': 'cashier', 'action': 'reduce', 'product_id': base.dipirona,
      'previous_quantity': 3.0, 'quantity': 2.0, 'amount': 12.9, 'user_id': allowedId, 'authorized_by': null,
      'changed_at': now.toUtc().toIso8601String(),
    });
    expect([sent.last['action'], sent.last['previous_quantity'], sent.last['quantity'], sent.last['amount']], ['remove', 4.0, 0.0, 51.6]);
  });

  test('sem a permissão, nada muda sem liberação; aumentar continua livre', () async {
    await start('cashier');
    final line = controller.cart.lines.single;
    controller.setQuantity(line, 2000);
    expect(noticeCode(), 'FA757');
    controller.remove(line);
    expect([controller.cart.lines.single.quantityMilli, changes()], [3000, isEmpty]);
    controller.setQuantity(line, 5000);
    expect(line.quantityMilli, 5000);
  });

  test('as permissões são separadas por ação', () async {
    await start('cashier');
    database.applyPage(PullPage(format: 3, until: '12', items: [
      base.user('019a0000-0000-7000-8000-0000000000a3', 23, 'Só Diminui', const ['sales.sell', 'pdv.sale_item_reduce']),
    ]), now: now);
    expect(await controller.authorizeItemChange(ItemChange.remove, '23', '2468'), isNull);
    expect(noticeCode(), 'FA757');
    expect((await controller.authorizeItemChange(ItemChange.reduce, '23', '2468'))?.code, 23);
  });

  test('orçamento: livre e sem registro', () async {
    await start('quote');
    final line = controller.cart.lines.single;
    controller.setQuantity(line, 1000);
    controller.remove(line);
    expect([controller.cart.isEmpty, changes()], [isTrue, isEmpty]);
  });

  test('autoatendimento: a permissão do caixa não vale; quem abriu o turno libera com o PIN', () async {
    await start('self_service', login: '22');
    final line = controller.cart.lines.single;
    controller.remove(line);
    expect(controller.cart.lines, hasLength(1));
    expect(await controller.authorizeItemChange(ItemChange.remove, '21', '2468'), isNull);
    final boss = await controller.authorizeItemChange(ItemChange.remove, '22', '2468');
    controller.remove(line, releasedBy: boss);
    expect(changes().single, allOf(containsPair('screen', 'self_service'), containsPair('user_id', bossId), containsPair('authorized_by', null)));
  });

  /// Dois Clonazepam na venda, com o operador sem as permissões, já esperando a receita.
  Future<void> startControlled() async {
    database = rx.seeded();
    database.applyPage(PullPage(format: 3, until: '12', items: [
      base.user(base.operatorId, 3, 'Operador', const ['sales.sell']),
      base.user(bossId, 22, 'Chefe', const ['sales.sell', ...cashier]),
    ]), now: rx.synced);
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => rx.synced),
      printer: () => FakePrinter(),
      terminalNumber: () => 1,
      clock: () => rx.synced,
    );
    await controller.login('3', '2468');
    controller.openShift(0);
    await controller.identifySeller('3');
    controller.scan('7890000000055');
    controller.setQuantity(controller.cart.lines.single, 2000);
    controller.startPayment();
    expect(controller.pendingControlled, isNotNull);
  }

  test('controlado: "Não vender" e receita com menos do que estava na venda seguem as permissões', () async {
    await startControlled();
    final batch = controller.controlledBatches(controller.pendingControlled!.product).firstWhere((batch) => batch.availableMilli >= 1000);
    expect(await controller.releaseControlled(form: rx.filled(), batchId: batch.id, quantityMilli: 1000), isFalse);
    expect(noticeCode(), 'FA757');
    expect(controller.cart.lines.single.quantityMilli, 2000);
    controller.dropControlled();
    expect(controller.cart.lines, hasLength(1));
    final boss = await controller.authorizeItemChange(ItemChange.remove, '22', '2468');
    controller.dropControlled(releasedBy: boss);
    expect(controller.cart.isEmpty, isTrue);
    expect(changes().single, allOf(containsPair('action', 'remove'), containsPair('authorized_by', bossId)));
  });

  test('controlado: com a liberação, a receita sai com menos e a redução é registrada', () async {
    await startControlled();
    final boss = await controller.authorizeItemChange(ItemChange.reduce, '22', '2468');
    final batch = controller.controlledBatches(controller.pendingControlled!.product).first;
    expect(await controller.releaseControlledBatches(form: rx.filled(), allocations: [(batch: batch, quantityMilli: 1000)], reducedBy: boss), isTrue);
    expect(controller.cart.lines.single.quantityMilli, 1000);
    expect(changes().single, allOf([
      containsPair('action', 'reduce'), containsPair('previous_quantity', 2.0), containsPair('quantity', 1.0),
      containsPair('user_id', base.operatorId), containsPair('authorized_by', bossId),
    ]));
  });

  testWidgets('janela da receita: vender menos pede o supervisor e segue para o pagamento', (tester) async {
    await tester.runAsync(startControlled);
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pump();
    await tester.tap(find.byKey(const Key('controlled-open')));
    await tester.pumpAndSettle();
    const fields = {
      'number': 'SP-123456', 'date': '20/11/2026', 'prescriberName': 'Dra. Fictícia', 'prescriberNumber': '123456',
      'prescriberState': 'SP', 'buyerName': 'Comprador Fictício', 'buyerDocument': '123456789', 'buyerIssuer': 'SSP', 'buyerState': 'SP',
    };
    for (final entry in fields.entries) {
      await tester.enterText(find.byKey(Key('rx-${entry.key}')), entry.value);
    }
    await tester.enterText(find.byKey(const Key('rx-quantity')), '1');
    await tester.pump();
    await tester.tap(find.byKey(const Key('rx-next')));
    await tester.pumpAndSettle();
    // Desistir da liberação volta para a receita, sem mudar a venda.
    await tester.tap(find.byKey(const Key('rx-release')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reduce-less')), findsNothing);
    await tester.tap(find.byKey(const Key('release-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('controlled-dialog')), findsOneWidget);
    expect(controller.cart.lines.single.quantityMilli, 2000);
    await tester.tap(find.byKey(const Key('rx-release')));
    await tester.pumpAndSettle();
    await release(tester, '22');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('controlled-dialog')), findsNothing);
    expect([controller.cart.lines.single.quantityMilli, controller.paying], [1000, true]);
    expect(changes().single, allOf(containsPair('action', 'reduce'), containsPair('authorized_by', bossId)));
  });

  testWidgets('tela: a lixeira pede o supervisor; Voltar não tira nada', (tester) async {
    await tester.runAsync(() => start('cashier'));
    await open(tester);
    await tester.tap(find.byKey(const Key('remove-0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('release-code')), findsOneWidget);
    await tester.tap(find.byKey(const Key('release-back')));
    await tester.pumpAndSettle();
    expect(controller.cart.lines, hasLength(1));
    await tester.tap(find.byKey(const Key('remove-0')));
    await tester.pumpAndSettle();
    await release(tester, '22');
    expect(controller.cart.isEmpty, isTrue);
    expect(changes().single, allOf(containsPair('user_id', base.operatorId), containsPair('authorized_by', bossId)));
  });

  testWidgets('tela: diminuir várias de uma vez, com um PIN só', (tester) async {
    await tester.runAsync(() => start('cashier', items: 5));
    await open(tester);
    await tester.tap(find.byKey(const Key('less-0')));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(find.byKey(const Key('reduce-more'))).onPressed, isNull);
    await tester.tap(find.byKey(const Key('reduce-less')));
    await tester.tap(find.byKey(const Key('reduce-less')));
    await tester.pumpAndSettle();
    await release(tester, '22');
    expect(controller.cart.lines.single.quantityMilli, 2000);
    expect(changes().single, allOf(containsPair('previous_quantity', 5.0), containsPair('quantity', 2.0)));
  });

  testWidgets('tela: com a permissão, sem janela nenhuma', (tester) async {
    await tester.runAsync(() => start('cashier', login: '21'));
    await open(tester);
    await tester.tap(find.byKey(const Key('less-0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('release-code')), findsNothing);
    expect(controller.cart.lines.single.quantityMilli, 2000);
    await tester.tap(find.byKey(const Key('remove-0')));
    await tester.pumpAndSettle();
    expect(controller.cart.isEmpty, isTrue);
  });

  testWidgets('liberação à distância: o pedido leva a permissão e a quantidade escolhida', (tester) async {
    remoteReleasePollInterval = const Duration(milliseconds: 50);
    final bodies = <Map<String, Object?>>[];
    await tester.runAsync(() => start('cashier', items: 5, call: (path, body) async {
      if (path.isEmpty) bodies.add(body!);
      return {'status': 'approved', 'releasedBy': {'id': bossId}};
    }));
    await open(tester);
    await tester.tap(find.byKey(const Key('less-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('reduce-less')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('remote-release')));
    for (var index = 0; index < 10; index += 1) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
    expect(bodies.single['permission'], 'pdv.sale_item_reduce');
    expect('${bodies.single['description']}', contains('de 5 para 3'));
    expect(controller.cart.lines.single.quantityMilli, 3000);
  });
}
