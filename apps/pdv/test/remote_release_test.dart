import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/credit_dialogs.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_dialogs.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/remote_release.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pos_test.dart' show FakePrinter, hashFor;

// Etapa 6, entrega 3b: liberação à distância no caixa. O operador pede, a janela espera a resposta
// da central e, aprovado, a operação segue como se o supervisor tivesse digitado o código e o PIN.

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const clerkId = '019a0000-0000-7000-8000-0000000000c1';
const supervisorId = '019a0000-0000-7000-8000-00000000000d';
const dipirona = '019a0000-0000-7000-8000-000000000027';

final synced = DateTime(2026, 12, 4, 10);
late String pin;

PullItem user(String id, int code, String name, List<String> permissions, [Map<String, num?> limits = const {}]) =>
    PullItem(type: 'user', id: id, data: {
      'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': permissions, 'limits': limits, 'pin_hash': pin,
    });

LocalDatabase seeded(String profile) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 3, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'last_quote_number': 3,
        'terminal_profile': profile,
        'seller_pin_required': false,
        'quote_validity_days': 0,
      }),
      user(operatorId, 3, 'Operador Centro', const ['sales.sell', 'sales.quote', 'pdv.quote_clear'], const {'sale_discount': 5}),
      user(clerkId, 6, 'Balconista Ana', const ['sales.quote', 'pdv.quote_clear']),
      user(supervisorId, 2, 'Gerente Centro', const ['sales.sell', 'sales.quote', 'pdv.sale_cancel', 'pdv.self_service_cancel'],
          const {'sale_discount': 15, 'credit_sale': 100}),
      PullItem(type: 'product', id: dipirona, data: {
        'code': 1, 'name': 'Dipirona 500 mg', 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': false,
        'controlled_class': null, 'max_discount': 20,
        'barcodes': [
          {'id': dipirona.replaceFirst('7000', '7001'), 'code': '7890000000017', 'is_primary': true, 'fraction_quantity': null},
        ],
        'taxes': const [],
      }),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
    ]),
    now: synced,
  );
  return database;
}

typedef Call = ({String path, Map<String, Object?>? body});

void main() {
  late LocalDatabase database;
  late PosController controller;
  late List<Call> calls;
  // Resposta da central por chamada (um ApiException é lançado).
  late Object? Function(String path, Map<String, Object?>? body) reply;
  final now = synced.add(const Duration(minutes: 5));

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  PosController build(String profile, {bool online = true}) {
    database = seeded(profile);
    calls = [];
    reply = (_, _) => <String, dynamic>{'status': 'pending'};
    return PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => FakePrinter(),
      terminalNumber: () => 1,
      clock: () => now,
      releaseCall: online
          ? (path, body) async {
              calls.add((path: path, body: body));
              final answer = reply(path, body);
              if (answer is ApiException) throw answer;
              return answer;
            }
          : null,
    );
  }

  tearDown(() => database.close());

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
  List<Map<String, dynamic>> discards() =>
      database.nextOutboxBatch().where((item) => item.kind == 'cart_discard').map((item) => item.payload).toList();

  Future<void> cashierWithItems(String profile, {bool online = true}) async {
    controller = build(profile, online: online);
    await controller.login('3', '2468');
    controller.openShift(0);
    await controller.identifySeller('6');
    controller.scan('7890000000017');
    controller.scan('7890000000017');
  }

  LocalUser person(String id) => database.userById(id)!;

  test('quem liberou à distância vale para uma conferência só, com as mesmas regras do balcão', () async {
    await cashierWithItems('cashier');
    // Sem liberação nenhuma, o descarte pede o supervisor.
    expect(await controller.discardCart(), isFalse);

    // Quem liberou não tem a permissão neste caixa: não vale.
    controller.useRemoteRelease(person(clerkId));
    expect(await controller.discardCart(), isFalse);
    expect(noticeCode(), 'FA757');
    // A liberação recusada não fica guardada para a próxima tentativa.
    expect(await controller.discardCart(), isFalse);

    controller.useRemoteRelease(person(supervisorId));
    expect(await controller.discardCart(), isTrue);
    expect(discards().single, containsPair('authorized_by', supervisorId));

    // Usada: a venda seguinte pede o supervisor de novo.
    await controller.identifySeller('6');
    controller.scan('7890000000017');
    expect(await controller.discardCart(), isFalse);
    expect(controller.cart.isEmpty, isFalse);
  });

  test('desconto: quem libera à distância precisa de limite que cubra, e nunca é o próprio operador', () async {
    await cashierWithItems('cashier');
    final line = controller.cart.lines.single;
    // 12% de R$ 20,00: passa do limite do operador (5%).
    controller.useRemoteRelease(person(supervisorId));
    expect(await controller.releaseDiscount(line, 240, '', '', 'Cliente antigo'), isTrue);
    expect(line.release?.supervisorId, supervisorId);

    // 18% passa do limite de quem liberou (15%).
    controller.useRemoteRelease(person(supervisorId));
    expect(await controller.releaseDiscount(line, 360, '', '', 'Cliente antigo'), isFalse);
    expect(noticeCode(), 'FA979');

    controller.useRemoteRelease(person(operatorId));
    expect(await controller.releaseDiscount(line, 240, '', '', 'Cliente antigo'), isFalse);
    expect(noticeCode(), 'FA982');
  });

  test('a chamada leva quem está no caixa; sem central ou sem internet, FA541', () async {
    await cashierWithItems('cashier');
    expect(controller.canRequestRemoteRelease, isTrue);
    final sent = await controller.remoteReleaseRequest('', {'permission': 'pdv.sale_cancel'});
    expect(sent.code, isNull);
    expect(calls.single.body, {'permission': 'pdv.sale_cancel', 'operatorId': operatorId});
    // A consulta é GET: sem corpo.
    await controller.remoteReleaseRequest('/abc');
    expect(calls.last, (path: '/abc', body: null));

    reply = (_, _) => const ApiException('FA001');
    expect((await controller.remoteReleaseRequest('', {})).code, 'FA541');
    reply = (_, _) => const ApiException('FA535');
    expect((await controller.remoteReleaseRequest('/abc/consume', {})).code, 'FA535');

    await cashierWithItems('cashier', online: false);
    expect(controller.canRequestRemoteRelease, isFalse);
    expect((await controller.remoteReleaseRequest('', {})).code, 'FA541');
  });

  Future<void> openDiscard(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('discard-cart')));
    await tester.pumpAndSettle();
  }

  testWidgets('tela: pede, espera e, aprovado, descarta a venda com quem liberou', (tester) async {
    await tester.runAsync(() => cashierWithItems('cashier'));
    var checks = 0;
    reply = (path, body) {
      if (path.endsWith('/consume')) {
        return <String, dynamic>{'status': 'used', 'releasedBy': {'id': supervisorId, 'name': 'Gerente Centro'}};
      }
      if (path.isEmpty) return <String, dynamic>{'id': body!['id'], 'status': 'pending'};
      checks += 1;
      return <String, dynamic>{'status': checks < 2 ? 'pending' : 'approved'};
    };
    await openDiscard(tester);
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('remote-release-waiting')), findsOneWidget);
    final request = calls.single;
    expect(request.path, '');
    expect(request.body, {
      'id': request.body!['id'], 'permission': 'pdv.sale_cancel', 'description': 'Cancelar venda: 1 item, total R\$ 20,00',
      'limitType': null, 'value': null, 'operatorId': operatorId,
    });
    final id = request.body!['id'];

    // Primeira consulta: ainda pendente. Segunda: aprovado, usa a liberação e segue.
    await tester.pump(remoteReleasePollInterval);
    expect(controller.cart.isEmpty, isFalse);
    await tester.pump(remoteReleasePollInterval);
    await tester.pumpAndSettle();
    expect(calls.map((c) => c.path).toList(), ['', '/$id', '/$id', '/$id/consume']);
    expect(controller.cart.isEmpty, isTrue);
    expect(find.byKey(const Key('remote-release-waiting')), findsNothing);
    expect(find.byKey(const Key('release-code')), findsNothing);
    expect(discards().single, containsPair('authorized_by', supervisorId));
  });

  testWidgets('tela: recusado mostra quem recusou e o motivo; a venda continua', (tester) async {
    await tester.runAsync(() => cashierWithItems('cashier'));
    reply = (path, body) => path.isEmpty
        ? <String, dynamic>{'status': 'pending'}
        : <String, dynamic>{'status': 'denied', 'answeredByName': 'Gerente Centro', 'reason': 'Venda já paga'};
    await openDiscard(tester);
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump(remoteReleasePollInterval);
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('remote-release-outcome'))).data, 'PEDIDO RECUSADO POR GERENTE CENTRO: VENDA JÁ PAGA');
    await tester.tap(find.byKey(const Key('remote-release-close')));
    await tester.pumpAndSettle();
    // Volta para a janela do código e do PIN; nada foi descartado nem cancelado na central.
    expect(find.byKey(const Key('release-code')), findsOneWidget);
    expect(controller.cart.isEmpty, isFalse);
    expect(calls.where((c) => c.path.endsWith('/cancel')), isEmpty);
  });

  testWidgets('tela: desistir cancela o pedido na central; vencido avisa', (tester) async {
    await tester.runAsync(() => cashierWithItems('cashier'));
    await openDiscard(tester);
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump();
    final id = calls.single.body!['id'];
    await tester.tap(find.byKey(const Key('remote-release-close')));
    await tester.pumpAndSettle();
    expect([calls.last.path, calls.last.body], ['/$id/cancel', {'operatorId': operatorId}]);
    expect(controller.cart.isEmpty, isFalse);

    // Outro pedido, que vence sem resposta.
    reply = (path, body) => <String, dynamic>{'status': path.isEmpty ? 'pending' : 'expired'};
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump(remoteReleasePollInterval);
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('remote-release-outcome'))).data, contains('EXPIROU'));
    await tester.tap(find.byKey(const Key('remote-release-close')));
    await tester.pumpAndSettle();
  });

  testWidgets('tela: sem internet avisa para chamar o supervisor; quem liberou e não está no caixa, FA542', (tester) async {
    await tester.runAsync(() => cashierWithItems('cashier'));
    reply = (_, _) => const ApiException('FA001');
    await openDiscard(tester);
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('remote-release-outcome'))).data, contains('PRECISA DE INTERNET'));
    await tester.tap(find.byKey(const Key('remote-release-close')));
    await tester.pumpAndSettle();

    reply = (path, body) {
      if (path.endsWith('/consume')) {
        return <String, dynamic>{'status': 'used', 'releasedBy': {'id': '019a0000-0000-7000-8000-0000000000ff', 'name': 'Outra pessoa'}};
      }
      return <String, dynamic>{'status': path.isEmpty ? 'pending' : 'approved'};
    };
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump(remoteReleasePollInterval);
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('remote-release-outcome'))).data, contains('AINDA NÃO ESTÁ CADASTRADO NESTE CAIXA'));
    expect(controller.cart.isEmpty, isFalse);
    await tester.tap(find.byKey(const Key('remote-release-close')));
    await tester.pumpAndSettle();
  });

  testWidgets('autoatendimento e caixa sem central: o botão não aparece', (tester) async {
    await tester.runAsync(() => cashierWithItems('self_service'));
    await openDiscard(tester);
    expect(find.byKey(const Key('release-code')), findsOneWidget);
    expect(find.byKey(const Key('remote-release')), findsNothing);
  });

  testWidgets('desconto: pede o motivo antes e manda o percentual como valor do limite', (tester) async {
    await tester.runAsync(() => cashierWithItems('cashier'));
    reply = (path, body) {
      if (path.endsWith('/consume')) {
        return <String, dynamic>{'status': 'used', 'releasedBy': {'id': supervisorId, 'name': 'Gerente Centro'}};
      }
      return <String, dynamic>{'status': path.isEmpty ? 'pending' : 'approved'};
    };
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () => showDiscountDialog(context, controller, controller.cart.lines.single),
        child: const Text('abrir'),
      ))),
    ));
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('discount-percent')), '12');
    await tester.tap(find.byKey(const Key('discount-apply')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('supervisor-code')), findsOneWidget);

    // Sem motivo, não pede.
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(tester.widget<Text>(find.byKey(const Key('discount-error'))).data, 'DIGITE O MOTIVO ANTES DE PEDIR A LIBERAÇÃO.');

    await tester.enterText(find.byKey(const Key('release-reason')), 'Cliente antigo');
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump(remoteReleasePollInterval);
    await tester.pumpAndSettle();
    expect(calls.first.body, containsPair('permission', 'sales.sell'));
    expect(calls.first.body, containsPair('limitType', 'sale_discount'));
    expect(calls.first.body, containsPair('value', 12.0));
    expect(calls.first.body, containsPair('description', 'Desconto de 12,00% em Dipirona 500 mg'));
    final line = controller.cart.lines.single;
    expect(line.manualDiscountCents, 240);
    expect(line.release, (supervisorId: supervisorId, supervisorName: 'Gerente Centro', reason: 'CLIENTE ANTIGO'));
    expect(find.byKey(const Key('supervisor-code')), findsNothing);
  });

  testWidgets('crediário: manda o valor como limite e devolve quem liberou', (tester) async {
    await tester.runAsync(() => cashierWithItems('cashier'));
    reply = (path, body) {
      if (path.endsWith('/consume')) {
        return <String, dynamic>{'status': 'used', 'releasedBy': {'id': supervisorId, 'name': 'Gerente Centro'}};
      }
      return <String, dynamic>{'status': path.isEmpty ? 'pending' : 'approved'};
    };
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    ({String supervisorId, String supervisorName, String reason})? release;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () async => release = await showCreditReleaseDialog(context, controller, 6000),
        child: const Text('abrir'),
      ))),
    ));
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('remote-release')));
    await tester.pump();
    await tester.pump(remoteReleasePollInterval);
    await tester.pumpAndSettle();
    expect(calls.first.body, containsPair('limitType', 'credit_sale'));
    expect(calls.first.body, containsPair('value', 60.0));
    expect(calls.first.body, containsPair('description', 'Crediário de R\$ 60,00 acima do limite'));
    expect(release?.supervisorId, supervisorId);
    expect(find.byKey(const Key('credit-release-dialog')), findsNothing);
  });
}
