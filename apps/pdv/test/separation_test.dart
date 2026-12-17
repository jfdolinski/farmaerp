import 'dart:io';

import 'package:farmaerp_pdv/core/local_logger.dart';
import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/separation_dialog.dart';
import 'package:farmaerp_pdv/pos/separation_work.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'caps_finders.dart';
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;
import 'menu_helper.dart';

// Separação dos pedidos de canais no PDV: a conferência local (como no caixa), a chamada à central
// com quem está no terminal e a tela (pegar, conferir, concluir, liberação sem conferir).
const separatorId = '019a0000-0000-7000-8000-0000000000c8';
const order = '019a0000-0000-7000-8000-0000000000fd';

Map<String, dynamic> detail({String status = 'pending', String? holder, bool prepaid = false, List<Map<String, dynamic>>? proposal}) => {
  'id': order, 'code': 'F000021', 'source': 'flow', 'external_id': 'PED-21', 'fulfillment': 'delivery',
  'delivery_address': 'Rua A, 100', 'prepaid': prepaid, 'contact_name': 'Joana', 'contact_phone': '41999990000',
  'customer_note': null, 'quoted_at': '2026-12-01T12:00:00Z', 'total': 25, 'status': status, 'holder_id': holder,
  'holder_name': holder == null ? null : 'Separador', 'claimed_at': holder == null ? null : '2026-12-01T12:05:00Z',
  'items': [
    {'line': 1, 'product_id': base.dipirona, 'product_code': 1, 'name': 'Dipirona 500 mg', 'quantity': 2, 'total': 20},
    {'line': 2, 'product_id': base.soro, 'product_code': 2, 'name': 'Soro Fisiológico', 'quantity': 1, 'total': 5},
  ],
  'proposal': proposal,
  'events': const [],
};

void main() {
  final now = DateTime.utc(2026, 12, 1, 15);

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  group('conferência da separação', () {
    test('soma o mesmo produto do pedido; leitura confere; a mais avisa; fora do pedido entra', () {
      final work = SeparationWork.fromDetail({
        ...detail(),
        'items': [
          {'product_id': base.dipirona, 'product_code': 1, 'name': 'Dipirona 500 mg', 'quantity': 1},
          {'product_id': base.dipirona, 'product_code': 1, 'name': 'Dipirona 500 mg', 'quantity': 1},
        ],
      }, clock: () => now);
      expect(work.lines.map((l) => [l.productId, l.orderedMilli, l.quantityMilli]).toList(), [[base.dipirona, 2000, 2000]]);
      final database = base.seeded();
      addTearDown(database.close);
      final dipirona = database.saleProductById(base.dipirona)!;
      final soro = database.saleProductById(base.soro)!;
      expect(work.read(dipirona, 0), 'FA975');
      expect(work.read(dipirona, 3), 'FA713');
      expect(work.read(dipirona, 1), isNull);
      expect(work.info, 'Conferido: Dipirona 500 mg (1 de 2).');
      expect(work.complete, isFalse);
      expect(work.read(dipirona, 1, typed: true), isNull);
      expect(work.read(dipirona, 1), 'FA712');
      expect(work.complete, isTrue);
      expect(work.changed, isFalse);
      expect(work.read(soro, 2), isNull);
      expect(work.lines.last.added, isTrue);
      expect(work.changed, isTrue);
      expect(work.events, [
        {'kind': 'quantity', 'product_id': base.dipirona, 'quantity': '1.000', 'at': '2026-12-01T15:00:00.000Z'},
        {'kind': 'added', 'product_id': base.soro, 'quantity': '2.000', 'at': '2026-12-01T15:00:00.000Z'},
      ]);
      // Tirar o produto que entrou some da lista; reiniciar zera o conferido e fica registrado.
      expect(work.setQuantity(work.lines.last, 0), isNull);
      expect(work.lines, hasLength(1));
      work.reset();
      expect([work.lines.single.checkedMilli, work.events.last['kind'], work.complete], [0, 'reset', false]);
      expect(work.payload(), {
        'items': [{'product_id': base.dipirona, 'quantity': '2.000'}],
        'complete': false,
        'events': work.events,
      });
      expect(work.payload(releaseUserId: 'x')['releaseUserId'], 'x');
    });

    test('mudar quantidade: o conferido acompanha; tirar o item do pedido deixa ele marcado como tirado', () {
      final work = SeparationWork.fromDetail(detail(), clock: () => now);
      final dipirona = work.lines.first;
      dipirona.checkedMilli = 2000;
      expect(work.setQuantity(dipirona, 1000), isNull);
      expect([dipirona.quantityMilli, dipirona.checkedMilli, dipirona.changed], [1000, 1000, true]);
      expect(work.setQuantity(work.lines.last, 0), isNull);
      expect(work.lines, hasLength(2));
      expect(work.lines.last.removed, isTrue);
      expect(work.kept, [dipirona]);
      expect(work.complete, isTrue);
      expect(work.progress, (checked: 1000, expected: 1000));
      expect(work.payload()['items'], [{'product_id': base.dipirona, 'quantity': '1.000'}]);
      expect(work.setQuantity(dipirona, -1), 'FA975');
    });

    test('pedido já pago: só diminuir ou tirar; produto fora do pedido não entra', () {
      final database = base.seeded();
      addTearDown(database.close);
      final work = SeparationWork.fromDetail(detail(prepaid: true), clock: () => now);
      expect(work.setQuantity(work.lines.first, 3000), 'FA717');
      expect(work.setQuantity(work.lines.first, 1000), isNull);
      expect(work.read(database.saleProductById(base.clonazepam)!, 1), 'FA717');
      expect(work.lines, hasLength(2));
    });
  });

  group('na tela', () {
    late FakeApi api;
    late LocalDatabase database;
    late PosController controller;
    late List<Map<String, Object?>> logged;

    setUp(() {
      logged = [];
      final logger = LocalLogger(directory: Directory.systemTemp.createTempSync('separacao-log'))..onEntry = logged.add;
      api = FakeApi();
      database = base.seeded();
      database.applyPage(
        PullPage(format: 3, until: '11', items: [
          base.user(separatorId, 8, 'Separador', const ['sales.sell', 'pdv.separation'], const {'sale_discount': 5}),
          base.user('019a0000-0000-7000-8000-0000000000c9', 9, 'Gerente Liberação', const ['sales.sell', 'pdv.checkout_release'], const {}),
        ]),
        now: base.synced,
      );
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
        printer: FakePrinter.new,
        terminalNumber: () => 1,
        customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
        findQuote: (key) => api.quote(accessToken: 't', key: key),
        separationCall: (path, body) => api.separation(accessToken: 't', path: path, body: body),
        logger: logger,
        clock: () => base.synced.add(const Duration(minutes: 5)),
      );
    });
    tearDown(() => database.close());

    test('a central recebe quem está no terminal; sem a permissão ou sem internet, avisa', () async {
      await controller.login('3', '2468');
      expect(controller.canSeparate, isFalse);
      expect((await controller.separationRequest((user) => '?userId=$user')).code, 'FA002');
      controller.logout();
      await controller.login('8', '2468');
      expect(controller.canSeparate, isTrue);
      api.separationReply = (path, body) => {'ok': true};
      expect((await controller.separationRequest((user) => '/$order?userId=$user')).data, {'ok': true});
      await controller.separationRequest((_) => '/$order/claim', {'takeOver': false});
      expect(api.separationCalls.map((c) => [c.path, c.body]).toList(), [
        ['/$order?userId=$separatorId', null],
        ['/$order/claim', {'takeOver': false, 'userId': separatorId}],
      ]);
      api.separationReply = (path, body) => const ApiException('FA001');
      expect((await controller.separationRequest((user) => '?userId=$user')).code, 'FA984');
      api.separationReply = (path, body) => const ApiException('FA716');
      expect((await controller.separationRequest((user) => '?userId=$user')).code, 'FA716');
    });

    test('aviso dos pedidos pendentes: conta, bipa quando chega pedido novo e some sem a permissão', () async {
      var alerts = 0;
      controller.separationAlert = () => alerts++;
      var pending = <Map<String, Object?>>[];
      api.separationReply = (path, body) => pending;
      await controller.login('8', '2468');
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [0, 0]);
      expect(api.separationCalls.last.path, '?userId=$separatorId&statuses=pending');
      pending = [{'id': order}, {'id': separatorId}];
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [2, 1]);
      // O mesmo número não bipa de novo; diminuir (alguém pegou) também não.
      await controller.refreshSeparationPending();
      pending = [{'id': order}];
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [1, 1]);
      pending = [{'id': order}, {'id': separatorId}];
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [2, 2]);
      // Sem resposta da central: mantém o último número.
      api.separationReply = (path, body) => const ApiException('FA001');
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [2, 2]);
      // Quem não separa não vê nem ouve o aviso.
      controller.logout();
      await controller.login('3', '2468');
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [null, 2]);
    });

    test('primeira consulta com pedidos esperando já bipa', () async {
      var alerts = 0;
      controller.separationAlert = () => alerts++;
      api.separationReply = (path, body) => [{'id': order}];
      await controller.login('8', '2468');
      await controller.refreshSeparationPending();
      expect([controller.separationPending, alerts], [1, 1]);
    });

    testWidgets('selo com os pendentes no botão Separação', (tester) async {
      api.separationReply = (path, body) => [{'id': order}, {'id': separatorId}, {'id': base.dipirona}];
      await tester.runAsync(() => controller.login('8', '2468'));
      controller.openShift(0);
      await tester.binding.setSurfaceSize(const Size(1500, 950));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(controller.separationPending, 3);
      expect(find.descendant(of: find.byKey(const Key('menu-sales')), matching: find.byKey(const Key('bar-count'))), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('bar-count')), matching: findText('3')), findsOneWidget);
      api.separationReply = (path, body) => <Map<String, Object?>>[];
      await tester.runAsync(controller.refreshSeparationPending);
      await tester.pump();
      expect(find.byKey(const Key('bar-count')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('pega o pedido, confere pela leitura, muda a quantidade e conclui com a liberação', (tester) async {
      await tester.runAsync(() => controller.login('8', '2468'));
      controller.openShift(0);
      // A tela abre pedindo o vendedor: com ele identificado, os menus ficam livres.
      await tester.runAsync(() => controller.identifySeller('8', '2468'));
      var status = 'pending';
      Map<String, Object?>? concluded;
      api.separationReply = (path, body) {
        if (path.startsWith('?')) {
          return [
            {'id': order, 'code': 'F000021', 'source': 'flow', 'fulfillment': 'delivery', 'customer_name': 'Joana', 'item_count': 2, 'status': status,
             'holder_name': status == 'separating' ? 'Separador' : null},
          ];
        }
        if (path.endsWith('/claim')) {
          status = 'separating';
          return {'status': 'separating', 'taken_over': false};
        }
        if (path.endsWith('/conclude')) {
          concluded = body;
          status = 'awaiting_customer';
          return {'status': 'awaiting_customer', 'proposal_id': 'p1'};
        }
        return detail(status: status, holder: status == 'separating' ? separatorId : null);
      };
      await tester.binding.setSurfaceSize(const Size(1500, 950));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await openMenuOf(tester, 'separation-open');
      expect(find.byKey(const Key('separation-open')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('scan-field')));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('separation-dialog')), findsOneWidget);
      // A primeira chamada é a contagem dos pendentes (aviso); a lista vem com os filtros da tela.
      expect(api.separationCalls.first.path, '?userId=$separatorId&statuses=pending');
      expect(api.separationCalls.map((call) => call.path), contains('?userId=$separatorId&statuses=pending%2Cseparating%2Crejected'));
      await tester.tap(find.byKey(const Key('separation-row-$order')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(findTextContaining('ENTREGA: RUA A, 100'), findsOneWidget);
      await tester.tap(find.byKey(const Key('separation-claim')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('separation-lines')), findsOneWidget);
      // Leitura: confere 1 dipirona; o soro sai do pedido.
      await tester.enterText(find.byKey(const Key('separation-scan')), '7890000000017');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(findTextContaining('CONFERIDO: DIPIRONA 500 MG (1 DE 2)'), findsOneWidget);
      await tester.ensureVisible(find.byKey(Key('separation-line-${base.soro}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('separation-line-${base.soro}')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('separation-remove')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('separation-remove')));
      await tester.pump();
      expect(findTextContaining('CONCLUIR E ENVIAR AO CLIENTE'), findsOneWidget);
      // Falta conferir 1: a liberação pede quem tem a permissão.
      await tester.tap(find.byKey(const Key('separation-conclude')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('release-code')), '9');
      await tester.enterText(find.byKey(const Key('release-pin')), '2468');
      await tester.tap(find.byKey(const Key('release-confirm')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pumpAndSettle();
      expect(concluded, {
        'items': [{'product_id': base.dipirona, 'quantity': '2.000'}],
        'complete': false,
        'events': const [],
        'releaseUserId': '019a0000-0000-7000-8000-0000000000c9',
        'userId': separatorId,
      });
      expect(findTextContaining('ENVIADO AO CLIENTE'), findsOneWidget);
      // Log do caixa: o que a separação fez, sem dados do cliente.
      final separation = [for (final entry in logged) if ('${entry['msg']}'.contains('epara')) entry];
      expect(separation.map((e) => e['msg']).toList(), ['Pedido novo na separação', 'Separação aberta', 'Pedido pego para separar', 'Separação concluída']);
      expect(separation.last, containsPair('quote_code', 'F000021'));
      expect(separation.last, containsPair('status', 'awaiting_customer'));
      expect(separation.last, containsPair('released', true));
      expect(separation.last, containsPair('supervisor_code', 9));
      expect(separation.last, containsPair('changed', true));
      expect(separation.last, containsPair('pending', 1));
      expect(separation.last['level'], 'warn');
      expect(logged.toString(), isNot(contains('Joana')));
      expect(logged.toString(), isNot(contains('Rua A')));
    });

    testWidgets('no caixa, separação concluída sem mudança vai direto para a venda, travada', (tester) async {
      await tester.runAsync(() => controller.login('8', '2468'));
      controller.openShift(0);
      var status = 'separating';
      api.separationReply = (path, body) {
        if (path.startsWith('?')) {
          return [{'id': order, 'code': 'F000021', 'source': 'flow', 'fulfillment': 'delivery', 'item_count': 2, 'status': status}];
        }
        if (path.endsWith('/conclude')) {
          status = 'ready';
          return {'status': 'ready', 'proposal_id': 'p1'};
        }
        return detail(status: status, holder: status == 'separating' ? separatorId : null);
      };
      api.quoteResponse['F000021'] = {
        ...detail(status: 'ready'), 'separated': true, 'card_number': null, 'seller_id': null, 'customer_id': null,
        'items': [
          {'line': 1, 'product_id': base.dipirona, 'quantity': 2, 'unit_price': 10, 'discount': 0, 'total': 20},
          {'line': 2, 'product_id': base.soro, 'quantity': 1, 'unit_price': 5, 'discount': 0, 'total': 5},
        ],
      };
      await tester.binding.setSurfaceSize(const Size(1500, 950));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () => showSeparationDialog(context, controller),
        child: const Text('abrir'),
      )))));
      await tester.tap(find.text('abrir'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('separation-row-$order')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      // Confere tudo pela quantidade.
      for (final (code, reads) in [('7890000000017', '2'), ('7890000000024', '1')]) {
        await tester.ensureVisible(find.byKey(const Key('separation-quantity')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('separation-quantity')));
        await tester.pumpAndSettle();
        await tester.enterText(find.byKey(const Key('separation-quantity-reads')), reads);
        await tester.enterText(find.byKey(const Key('separation-quantity-code')), code);
        await tester.tap(find.byKey(const Key('separation-quantity-confirm')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const Key('separation-conclude')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('separation-dialog')), findsNothing);
      expect([controller.cart.quoteCode, controller.cart.locked, controller.cart.checkout, controller.cart.lines.length], ['F000021', true, false, 2]);
      expect(controller.cart.delivery?.address, 'Rua A, 100');
    });

    testWidgets('outra pessoa separando: tomar o pedido; pronto mostra os itens separados', (tester) async {
      await tester.runAsync(() => controller.login('8', '2468'));
      api.separationReply = (path, body) {
        if (path.startsWith('?')) {
          return [{'id': order, 'code': 'F000021', 'source': 'flow', 'fulfillment': 'pickup', 'item_count': 2, 'status': 'separating', 'holder_name': 'Outra'}];
        }
        return detail(status: 'separating', holder: '019a0000-0000-7000-8000-0000000000aa');
      };
      await tester.binding.setSurfaceSize(const Size(1500, 950));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () => showSeparationDialog(context, controller),
        child: const Text('abrir'),
      )))));
      await tester.tap(find.text('abrir'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('separation-row-$order')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('separation-take')), findsOneWidget);
      expect(find.byKey(const Key('separation-lines')), findsNothing);
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('separation-cancel'))).onPressed, isNull);
      await tester.tap(find.byKey(const Key('separation-take')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(api.separationCalls.where((c) => c.path.endsWith('/claim')).single.body, {'takeOver': true, 'userId': separatorId});

      api.separationReply = (path, body) {
        if (path.startsWith('?')) return [{'id': order, 'code': 'F000021', 'source': 'flow', 'fulfillment': 'pickup', 'item_count': 1, 'status': 'ready'}];
        return detail(status: 'ready', proposal: [
          {'line': 1, 'product_id': base.dipirona, 'product_code': 1, 'name': 'Dipirona 500 mg', 'quantity': 1, 'total': 10},
        ]);
      };
      await tester.tap(find.byKey(const Key('separation-filter-ready')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('separation-row-$order')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(findTextContaining('ITENS SEPARADOS'), findsOneWidget);
      expect(findTextContaining('PUXE NO CAIXA PELO CÓDIGO F000021'), findsOneWidget);
      expect(find.byKey(const Key('separation-claim')), findsNothing);
      expect(find.byKey(const Key('separation-cancel')), findsNothing);
    });
  });
}
