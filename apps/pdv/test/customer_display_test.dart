import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/core/local_logger.dart';
import 'package:farmaerp_pdv/display/customer_bar.dart';
import 'package:farmaerp_pdv/display/display_dialog.dart';
import 'package:farmaerp_pdv/display/display_server.dart';
import 'package:farmaerp_pdv/display/sale_state.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi, MemoryStore;
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Tela do cliente: desligada não abre porta; só o tablet pareado recebe a venda, em tempo real, sem
// dado pessoal e sem o nome do controlado.
void main() {
  late LocalDatabase database;
  late PosController controller;
  late MemoryStore store;
  late DisplayServer server;
  late DateTime now;
  late _Pins pins;
  late _Api api;
  late LocalLogger logger;
  late Directory logs;

  setUpAll(() async => base.pin = await hashFor('2468'));

  DisplayServer newServer() => DisplayServer(
    controller: controller,
    database: database,
    store: store,
    port: 0,
    address: InternetAddress.loopbackIPv4,
    hosts: () async => ['127.0.0.1'],
    logger: logger,
    pinApi: pins,
    askFor: const Duration(milliseconds: 900),
    answerFor: const Duration(milliseconds: 300),
    downloadUrl: 'https://api.exemplo/app-cliente',
    clock: () => now,
    heartbeat: const Duration(milliseconds: 100),
    doneFor: const Duration(milliseconds: 300),
    handshakeLimit: const Duration(milliseconds: 800),
  );

  setUp(() {
    now = DateTime(2026, 12, 3, 10);
    database = base.seeded();
    store = MemoryStore();
    pins = _Pins();
    api = _Api();
    logs = Directory.systemTemp.createTempSync('tela-cliente');
    logger = LocalLogger(directory: logs);
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
      clock: () => base.synced.add(const Duration(minutes: 5)),
    );
    server = newServer();
  });
  tearDown(() {
    server.dispose();
    database.close();
  });

  Future<void> openSale() async {
    await controller.login('3', '2468');
    controller.openShift(0);
    await controller.identifySeller('3');
  }

  Future<DisplayKey> pair(DisplayServer target) async =>
      DisplayClient.pair(await target.createOffer(), name: 'tablet', store: (_) async {});

  Future<void> until(bool Function() ready) async {
    for (var i = 0; i < 100 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    expect(ready(), isTrue);
  }

  test('o programa do tablet acompanha o PDV de verdade: venda, reinício, esquecer e parear de novo', () async {
    final links = _Links();
    final tablet = DisplaySession(
      store: links,
      onChange: () {},
      retryAfter: const Duration(milliseconds: 30),
      retryLimit: const Duration(milliseconds: 60),
      allowHost: (_) => true,
      neighbors: () async => const [],
    );
    addTearDown(tablet.stop);
    await openSale();
    await tablet.pair(await server.createOffer());
    tablet.start();
    await until(() => server.connected && tablet.state != null);
    controller.scan('7890000000017');
    await until(() => tablet.state?.items.length == 1);
    final port = server.boundPort!;
    server.dispose();
    await until(() => tablet.state == null);
    server = DisplayServer(
      controller: controller,
      database: database,
      store: store,
      port: port,
      address: InternetAddress.loopbackIPv4,
      hosts: () async => ['127.0.0.1'],
      clock: () => now,
    );
    await server.start();
    await until(() => tablet.state?.items.length == 1);
    await server.forget();
    await until(() => tablet.state == null && !server.connected);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect([tablet.state, server.connected], [null, false]);
    await tablet.pair(await server.createOffer());
    await until(() => tablet.state?.items.length == 1);
    expect(links.links, hasLength(1));
  });

  test('começa desligada, sem porta; ligar, reabrir o PDV e desligar', () async {
    await server.start();
    expect([server.enabled, server.boundPort], [false, null]);
    await server.enable();
    final again = newServer();
    await again.start();
    expect(again.enabled, isTrue);
    again.dispose();
    final port = server.boundPort!;
    await server.disable();
    await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()));
    expect(database.setting(DisplayServer.enabledKey), isNull);
  });

  test('porta ocupada: avisa com FA600 e continua desligada', () async {
    final busy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final blocked = DisplayServer(controller: controller, database: database, store: store, port: busy.port, address: InternetAddress.loopbackIPv4);
    await expectLater(blocked.enable(), throwsA(isA<PosException>().having((e) => e.code, 'code', 'FA600')));
    expect(blocked.enabled, isFalse);
    expect(database.setting(DisplayServer.enabledKey), isNull);
    blocked.dispose();
    await busy.close();
  });

  test('pareia, recebe a venda mudar, o pagamento, a conclusão e o caixa livre', () async {
    await openSale();
    final key = await pair(server);
    expect([server.paired, server.offer], [true, null]);
    final client = await DisplayClient.connect('127.0.0.1', server.boundPort!, key, name: 'tablet');
    final states = <DisplayState>[];
    client.states().listen(states.add);
    await until(() => states.isNotEmpty);
    expect([states.last.phase, states.last.store], [DisplayPhase.idle, 'Farmácia Demonstração']);
    expect(states.last.appUrl, 'https://api.exemplo/app-cliente');
    controller.scan('7890000000017');
    await until(() => states.last.items.length == 1);
    expect([states.last.phase, states.last.totalCents], [DisplayPhase.sale, controller.cart.totalCents]);
    controller.startPayment();
    final total = controller.cart.totalCents;
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: total + 500));
    await until(() => states.last.phase == DisplayPhase.paying && states.last.payments.isNotEmpty);
    expect([states.last.payments.single.label, states.last.changeCents], ['Dinheiro', 500]);
    await controller.finish();
    expect(controller.lastSale, isNotNull);
    await until(() => states.last.phase == DisplayPhase.done);
    expect([states.last.totalCents, states.last.changeCents, states.last.items], [total, 500, isEmpty]);
    await until(() => states.last.phase == DisplayPhase.idle);
    client.close();
    await until(() => !server.connected);
  });

  test('controlado sai sem o nome e nada do cliente vai para a tela', () async {
    await openSale();
    final person = SaleCustomer(id: base.customerId, name: 'Fulana de Teste', code: 77, documentMasked: '***.111.***-**', phone: '41988887777', address: 'Rua Secreta, 9');
    final product = database.saleProductById(base.clonazepam)!;
    controller.cart
      ..customer = person
      ..lines.add(CartLine(product: product, quantityMilli: 1000, unitPriceCents: 1500));
    final text = jsonEncode(displayStateOf(controller).toJson());
    expect(text, contains('Medicamento'));
    expect(text, contains('"customer":"Fulana"'));
    for (final secret in [product.name, person.name, 'Teste', '111', person.phone!, person.address!, person.id, product.id]) {
      expect(text, isNot(contains(secret)), reason: secret);
    }
  });

  const cpf = '11144477735';

  Future<(DisplaySession, List<Map<String, dynamic>>)> tablet() async {
    final session = DisplaySession(
      store: _Links(), onChange: () {}, retryAfter: const Duration(milliseconds: 30), allowHost: (_) => true, neighbors: () async => const [],
    );
    addTearDown(session.stop);
    final replies = <Map<String, dynamic>>[];
    session.onReply = replies.add;
    await session.pair(await server.createOffer());
    session.start();
    await until(() => server.connected && session.state != null);
    return (session, replies);
  }

  test('situação: fechado sem turno, bloqueado sem operador ou sem vendedor, aberto, e sem cliente fora do aberto', () async {
    CashierStatus status() => cashierStatusOf(controller);
    expect(status(), CashierStatus.closed);
    await controller.login('3', '2468');
    expect(status(), CashierStatus.closed);
    controller.openShift(0);
    expect(status(), CashierStatus.blocked);
    await controller.identifySeller('3');
    expect(status(), CashierStatus.open);
    controller.cart.customer = const SaleCustomer(id: base.customerId, name: 'Fulana', code: 1);
    controller.sellerLock = true;
    expect(status(), CashierStatus.blocked);
    expect(displayStateOf(controller, customerRef: 'x').customer, '');
    controller.sellerLock = false;
    controller.cart.customer = null;
    controller.logout();
    expect(status(), CashierStatus.blocked);
  });

  test('CPF: só vale com o operador confirmando; recusa, desistência, prazo e CPF sem cadastro', () async {
    await openSale();
    final (session, _) = await tablet();
    expect(session.state!.canIdentify, isTrue);
    await session.send({'t': 'cpf', 'cpf': '11144477734'});
    await session.send({'t': 'cpf', 'cpf': cpf});
    await until(() => session.state?.step == CustomerStep.waiting);
    expect([server.requestedCpf, session.state!.canIdentify, controller.cart.customer], ['111.444.777-35', false, null]);
    expect(jsonEncode(session.state!.toJson()), isNot(contains('111')));
    server.refuseCpf();
    await until(() => session.state?.step == CustomerStep.refused);
    await until(() => session.state?.step == CustomerStep.none);
    await session.send({'t': 'cpf', 'cpf': cpf});
    await until(() => server.requestedCpf != null);
    await session.send({'t': 'cancel'});
    await until(() => server.requestedCpf == null);
    await session.send({'t': 'cpf', 'cpf': cpf});
    await until(() => server.requestedCpf != null);
    await until(() => server.requestedCpf == null);
    expect(controller.cart.customer, isNull);
    await session.send({'t': 'cpf', 'cpf': cpf});
    await until(() => server.requestedCpf != null);
    await server.acceptCpf();
    await until(() => session.state?.step == CustomerStep.notFound);
    expect([api.queries, controller.cart.customer], [[cpf], null]);
    await until(() => session.state?.step == CustomerStep.none);
    api.found = true;
    await session.send({'t': 'cpf', 'cpf': cpf});
    await until(() => server.requestedCpf != null);
    await server.acceptCpf();
    await until(() => session.state?.customer == 'Fulana');
    expect([controller.cart.customer!.id, server.requestedCpf, session.state!.canIdentify], [base.customerId, null, false]);
    expect(session.state!.customerRef, isNotEmpty);
  });

  test('CPF: pagamento, tablet que sai e caixa bloqueado cancelam o pedido', () async {
    await openSale();
    controller.scan('7890000000017');
    final (session, _) = await tablet();
    Future<void> ask() async {
      await session.send({'t': 'cpf', 'cpf': cpf});
      await until(() => server.requestedCpf != null);
    }

    await ask();
    controller.startPayment();
    expect(server.requestedCpf, isNull);
    await until(() => session.state?.phase == DisplayPhase.paying);
    await session.send({'t': 'cpf', 'cpf': cpf});
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(server.requestedCpf, isNull);
    controller.backToItems();
    await until(() => session.state?.canIdentify ?? false);
    await ask();
    await session.stop();
    await until(() => server.requestedCpf == null);
  });

  test('CPF na nota pelo tablet: vai direto, mascarado na tela; com cadastro o operador escolhe identificar', () async {
    await openSale();
    controller.scan('7890000000017');
    final (session, _) = await tablet();
    expect(session.state!.canInvoiceDocument, isTrue);
    await session.send({'t': 'document', 'document': '11144477734'});
    await session.send({'t': 'document', 'document': '12ABC34501DE35'});
    await session.send({'t': 'document', 'document': cpf});
    await until(() => controller.cart.invoiceDocument == cpf);
    await until(() => session.state?.invoiceDocument == '111.***.***-35');
    expect(jsonEncode(session.state!.toJson()), isNot(contains('444')));
    // Sem cadastro: só a nota, o operador não precisa fazer nada.
    expect([api.queries, server.requestedCpf, controller.cart.customer], [[cpf], null, null]);
    api.found = true;
    await session.send({'t': 'document', 'document': '11222333000181'});
    await until(() => server.requestedCpf != null);
    expect([controller.cart.invoiceDocument, server.requestedCpf, server.requestedOnInvoice], ['11222333000181', '11.222.333/0001-81', true]);
    await until(() => session.state?.step == CustomerStep.waiting);
    // "Só na nota": o documento fica, sem cliente.
    server.refuseCpf();
    await until(() => session.state?.step == CustomerStep.none);
    expect([controller.cart.invoiceDocument, controller.cart.customer], ['11222333000181', null]);
    await session.send({'t': 'document', 'document': cpf});
    await until(() => server.requestedCpf != null);
    await server.acceptCpf();
    await until(() => session.state?.customer == 'Fulana');
    expect([controller.cart.customer!.id, controller.cart.invoiceDocument], [base.customerId, cpf]);
  });

  test('CPF na nota: o tablet pergunta junto no pagamento; "Não quero" segue sem; caixa fechado não oferece', () async {
    await openSale();
    controller.scan('7890000000017');
    final (session, _) = await tablet();
    controller.startPayment();
    await until(() => session.state?.askInvoiceDocument ?? false);
    await session.send({'t': 'noDocument'});
    await until(() => !(session.state?.askInvoiceDocument ?? true));
    expect([controller.asksInvoiceDocument, controller.cart.invoiceDocument], [false, null]);
    controller.backToItems();
    controller.logout();
    await until(() => !(session.state?.canInvoiceDocument ?? true));
    await session.send({'t': 'document', 'document': cpf});
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(controller.cart.invoiceDocument, isNull);
  });

  test('saldos: PIN conferido na central, recusa com a mensagem do catálogo e nada no log', () async {
    await openSale();
    final (session, replies) = await tablet();
    controller.cart.customer = const SaleCustomer(id: base.customerId, name: 'Fulana de Teste', code: 77);
    controller.notifyListeners();
    await until(() => session.state?.customer == 'Fulana');
    final ref = session.state!.customerRef;
    await session.send({'t': 'pin', 'pin': '2580', 'ref': 'outro'});
    await session.send({'t': 'newPin', 'pin': '2580', 'ref': ref}); // ninguém pediu
    await session.send({'t': 'pin', 'pin': '2580', 'ref': ref});
    await until(() => replies.length == 1);
    expect(pins.calls, ['balances ${base.customerId} 2580']);
    expect(replies.single['data'], {'cashback': {'available': 12.5}});
    expect(jsonEncode(session.state!.toJson()), isNot(contains('12.5')));
    for (final (code, shown) in [('FA517', 'FA517'), ('FA001', 'FA984')]) {
      pins.error = code;
      replies.clear();
      await session.send({'t': 'pin', 'pin': '2580', 'ref': ref});
      await until(() => replies.length == 1);
      expect([replies.single['t'], replies.single['code'], '${replies.single['message']}'.isNotEmpty], ['fail', shown, true]);
    }
    // O cliente mudou enquanto a central respondia: o saldo não sai.
    pins
      ..error = null
      ..hold = Completer<void>();
    replies.clear();
    await session.send({'t': 'pin', 'pin': '2580', 'ref': ref});
    await until(() => pins.calls.length == 4);
    controller.cart.customer = const SaleCustomer(id: base.supervisorId, name: 'Outra Pessoa', code: 78);
    controller.notifyListeners();
    pins.hold!.complete();
    await until(() => session.state?.customer == 'Outra');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(replies, isEmpty);
    expect(session.state!.customerRef, isNot(ref));
    // Sem a hora: os segundos do registro podem coincidir com o saldo.
    final written = logs.listSync(recursive: true).whereType<File>().map((file) => file.readAsStringSync()).join()
        .replaceAll(RegExp('"time":"[^"]*"'), '');
    expect(written, contains('FA517'));
    for (final secret in ['2580', cpf, 'Fulana', base.customerId, '12.5']) {
      expect(written, isNot(contains(secret)));
    }
  });

  test('PIN novo: pedido pelo operador, gravado em nome de quem liberou; recusado continua aberto', () async {
    await openSale();
    final (session, replies) = await tablet();
    server.askPin(base.supervisorId);
    expect(server.choosingPin, isFalse); // sem cliente
    controller.cart.customer = const SaleCustomer(id: base.customerId, name: 'Fulana', code: 77);
    controller.notifyListeners();
    server.askPin(base.supervisorId);
    await until(() => session.state?.step == CustomerStep.newPin);
    final ref = session.state!.customerRef;
    pins.error = 'FA965';
    await session.send({'t': 'newPin', 'pin': '1234', 'ref': ref});
    await until(() => replies.length == 1);
    expect([replies.single['code'], server.choosingPin], ['FA965', true]);
    pins.error = null;
    await session.send({'t': 'newPin', 'pin': '2580', 'ref': ref});
    await until(() => replies.length == 2);
    expect([replies.last['t'], server.choosingPin, pins.calls.last], ['pinSaved', false, 'save ${base.supervisorId} ${base.customerId} 2580']);
    server.askPin(base.supervisorId);
    controller.cart.customer = null;
    controller.notifyListeners();
    expect(server.choosingPin, isFalse);
  });

  test('autoatendimento não pede CPF nem PIN', () async {
    database.applyPage(
      const PullPage(format: 3, until: '11', items: [
        PullItem(type: 'fiscal', id: base.branchId, data: {
          'branch': {'id': base.branchId, 'name': 'Loja', 'cnpj': '11222333000181'},
          'company': {'trade_name': 'Loja'},
          'series': [],
          'terminal_profile': 'self_service',
        }),
      ]),
      now: base.synced,
    );
    expect(controller.screen, 'self_service');
    await openSale();
    final (session, _) = await tablet();
    await session.send({'t': 'cpf', 'cpf': cpf});
    controller.cart.customer = const SaleCustomer(id: base.customerId, name: 'Fulana', code: 77);
    controller.notifyListeners();
    await until(() => session.state?.customer == 'Fulana');
    expect([server.requestedCpf, server.canAskPin], [null, false]);
  });

  testWidgets('faixa do caixa: confirmar o CPF e pedir o PIN com liberação', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fake = _Server(controller: controller, database: database, store: store);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CustomerBar(controller: controller, server: fake))));
    expect(find.byType(Row), findsNothing);
    fake.set(cpf: '111.444.777-35');
    await tester.pump();
    expect(find.textContaining('111.444.777-35'), findsOneWidget);
    await tester.tap(find.byKey(const Key('customer-bar-accept')));
    await tester.tap(find.byKey(const Key('customer-bar-refuse')));
    expect(fake.calls, ['accept', 'refuse']);
    controller.cart.customer = const SaleCustomer(id: base.customerId, name: 'Fulana', code: 77);
    fake.set(can: true);
    await tester.pump();
    await tester.tap(find.byKey(const Key('customer-bar-pin')));
    await tester.pumpAndSettle();
    // Sem a permissão: pede a liberação, e nada vai ao tablet antes.
    expect(find.byType(Dialog), findsOneWidget);
    expect(fake.calls, ['accept', 'refuse']);
    await tester.pumpWidget(const SizedBox());
    fake.dispose();
  });

  test('QR Code vale uma vez, vence e o novo cancela o anterior', () async {
    final first = await server.createOffer();
    final second = await server.createOffer();
    await expectLater(DisplayClient.pair(first, name: 'x', store: (_) async {}), throwsA(anything));
    await DisplayClient.pair(second, name: 'x', store: (_) async {});
    await expectLater(DisplayClient.pair(second, name: 'x', store: (_) async {}), throwsA(anything));
    final late = await server.createOffer();
    now = now.add(const Duration(minutes: 5));
    expect(server.offer, isNull);
    await expectLater(DisplayClient.pair(late, name: 'x', store: (_) async {}), throwsA(anything));
  });

  test('tablet desconhecido ou com segredo errado não recebe nada', () async {
    await openSale();
    final key = await pair(server);
    for (final wrong in [DisplayKey(id: 'outro', secret: key.secret), DisplayKey(id: key.id, secret: randomToken(32))]) {
      final states = <DisplayState>[];
      try {
        final client = await DisplayClient.connect('127.0.0.1', server.boundPort!, wrong, name: 'x');
        await client.states().forEach(states.add);
      } catch (_) {}
      expect(states, isEmpty);
      expect(server.connected, isFalse);
    }
  });

  test('trocar o tablet: o anterior fica até o novo guardar a chave; depois cai. Esquecer derruba o atual', () async {
    final old = await pair(server);
    final client = await DisplayClient.connect('127.0.0.1', server.boundPort!, old, name: 'velho');
    client.states().listen((_) {}, onError: (_) {});
    await until(() => server.connected);
    await expectLater(
      DisplayClient.pair(await server.createOffer(), name: 'novo', store: (_) async => throw StateError('sem espaço')),
      throwsStateError,
    );
    expect(server.connected, isTrue);
    final fresh = await pair(server);
    await until(() => !server.connected);
    final current = await DisplayClient.connect('127.0.0.1', server.boundPort!, fresh, name: 'novo');
    current.states().listen((_) {}, onError: (_) {});
    await until(() => server.connected);
    await server.forget();
    expect([server.paired, server.connected], [false, false]);
  });

  test('só a rede da loja é atendida', () {
    bool local(String ip) => isLocalAddress(InternetAddress(ip));
    expect([local('10.1.2.3'), local('172.16.0.1'), local('172.31.0.1'), local('192.168.0.9'), local('127.0.0.1')], everyElement(isTrue));
    expect([local('8.8.8.8'), local('172.32.0.1'), local('172.15.0.1'), local('192.169.0.1'), local('fe80::1')], everyElement(isFalse));
  });

  testWidgets('sem a permissão, a janela pede a liberação; com ela, mostra o estado e o botão de parear', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(onPressed: () => showCustomerDisplaySettings(context, controller, server), child: const Text('abrir')),
      ),
    ));
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('display-pair')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(home: CustomerDisplayDialog(server: server)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('display-pair')), findsOneWidget);
    // Passo 1: baixar o app. Passo 2: vincular.
    expect(find.byKey(const Key('display-download-qr')), findsOneWidget);
    expect(find.byKey(const Key('display-qr')), findsNothing);
    expect(find.text('JÁ INSTALEI: VINCULAR TABLET'), findsOneWidget);
    Future<void> link() async {
      await tester.runAsync(() async {
        tester.widget<FilledButton>(find.byKey(const Key('display-pair'))).onPressed!();
        for (var i = 0; i < 100 && server.offer == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
    }

    await link();
    expect(find.byKey(const Key('display-qr')), findsOneWidget);
    expect(find.byKey(const Key('display-download-qr')), findsNothing);
    // Voltar para baixar invalida o código de vincular.
    await tester.tap(find.byKey(const Key('display-download')));
    await tester.pumpAndSettle();
    expect(server.offer, isNull);
    expect(find.byKey(const Key('display-download-qr')), findsOneWidget);
    await tester.runAsync(server.disable);
  });
}

class _Server extends DisplayServer {
  _Server({required super.controller, required super.database, required super.store});

  final calls = <String>[];
  String? _cpf;
  bool _can = false;

  void set({String? cpf, bool can = false}) {
    _cpf = cpf;
    _can = can;
    notifyListeners();
  }

  @override
  String? get requestedCpf => _cpf;
  @override
  bool get canAskPin => _can;
  @override
  Future<void> acceptCpf() async => calls.add('accept');
  @override
  void refuseCpf() => calls.add('refuse');
  @override
  void askPin(String operatorId) => calls.add('pin $operatorId');
}

class _Api extends FakeApi {
  bool found = false;
  final queries = <String>[];

  @override
  Future<List<CustomerSummary>> searchCustomers({required String accessToken, required String query}) async {
    queries.add(query);
    return [if (found) const CustomerSummary(id: base.customerId, code: 77, personType: 'individual', name: 'Fulana de Teste')];
  }

  @override
  Future<PullItem> customer({required String accessToken, required String id}) async =>
      PullItem(type: 'customer', id: id, data: const {'code': 77, 'person_type': 'individual', 'name': 'Fulana de Teste', 'document': '11144477735', 'search_text': 'fulana de teste'});
}

class _Pins implements CustomerPinApi {
  final calls = <String>[];
  String? error;
  Completer<void>? hold;

  @override
  Future<void> savePin({required String operatorId, required String customerId, required String pin}) async {
    calls.add('save $operatorId $customerId $pin');
    if (error != null) throw ApiException(error!);
  }

  @override
  Future<Map<String, dynamic>> balances({required String customerId, required String pin}) async {
    calls.add('balances $customerId $pin');
    await hold?.future;
    if (error != null) throw ApiException(error!);
    return {'cashback': {'available': 12.5}};
  }
}

class _Links implements LinkStore {
  List<DisplayLink> links = [];
  @override
  Future<List<DisplayLink>> load() async => links;
  @override
  Future<void> save(List<DisplayLink> next) async => links = next;
}
