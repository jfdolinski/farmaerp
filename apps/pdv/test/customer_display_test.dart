import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:farmaerp_pdv/display/display_dialog.dart';
import 'package:farmaerp_pdv/display/display_server.dart';
import 'package:farmaerp_pdv/display/sale_state.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show MemoryStore;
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

  setUpAll(() async => base.pin = await hashFor('2468'));

  DisplayServer newServer() => DisplayServer(
    controller: controller,
    database: database,
    store: store,
    port: 0,
    address: InternetAddress.loopbackIPv4,
    hosts: () async => ['127.0.0.1'],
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
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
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
    for (final secret in [product.name, person.name, '111', person.phone!, person.address!, person.id, product.id]) {
      expect(text, isNot(contains(secret)), reason: secret);
    }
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

class _Links implements LinkStore {
  List<DisplayLink> links = [];
  @override
  Future<List<DisplayLink>> load() async => links;
  @override
  Future<void> save(List<DisplayLink> next) async => links = next;
}
