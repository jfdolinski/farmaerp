import 'dart:convert';

import 'package:farmaerp_pdv/core/server_clock.dart';
import 'package:farmaerp_pdv/core/server_clock_watch.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'caps_finders.dart';
import 'cash_test.dart' show seeded, synced;
import 'cash_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Hora do servidor no PDV: relógio do aparelho adiantado, atrasado, mudado com o PDV aberto e sem internet.

void main() {
  final real = synced.add(const Duration(minutes: 5)).toUtc();
  late DateTime device;
  late Duration ran;

  setUpAll(() async => base.pin = await hashFor('2468'));
  setUp(() {
    device = real;
    ran = Duration.zero;
  });

  ServerClock build({bool pausesAsleep = false}) => ServerClock(device: () => device, elapsed: () => ran, pausesAsleep: pausesAsleep);

  /// O tempo passa no relógio e no cronômetro.
  void pass(Duration time) {
    device = device.add(time);
    ran += time;
  }

  // A resposta vem sem os milésimos: a conferência soma meio segundo.
  Matcher about(DateTime expected) =>
      predicate<DateTime>((value) => value.difference(expected).abs() <= const Duration(seconds: 1), 'perto de $expected');

  for (final (name, error) in [('adiantado', const Duration(days: 3)), ('atrasado', const Duration(hours: -2))]) {
    test('relógio $name: vale a hora do servidor, e ela anda com o tempo', () {
      device = real.add(error);
      final clock = build();
      expect(clock.now(), device);
      expect(clock.wrong, isFalse);
      clock.check(real, roundTrip: const Duration(milliseconds: 200));
      expect(clock.now(), about(real));
      expect(clock.now().isUtc, isFalse);
      expect(clock.wrong, isTrue);
      expect(clock.drift.inMinutes, closeTo(error.inMinutes, 1));
      pass(const Duration(hours: 5));
      expect(clock.now(), about(real.add(const Duration(hours: 5))));
    });
  }

  test('mudar o relógio com o PDV aberto não muda a hora das vendas', () {
    final clock = build()..check(real, roundTrip: Duration.zero);
    expect(clock.wrong, isFalse);
    device = device.add(const Duration(days: 1));
    expect(clock.now(), about(real));
    expect(clock.wrong, isTrue);
    device = device.subtract(const Duration(days: 2));
    expect(clock.now(), about(real));
    // Acertou o relógio: o aviso some.
    device = real;
    expect(clock.wrong, isFalse);
  });

  test('aparelho que dorme: o cronômetro parou, o relógio andou, e vale o relógio', () {
    final clock = build(pausesAsleep: true)..check(real, roundTrip: Duration.zero);
    device = device.add(const Duration(hours: 8));
    expect(clock.now(), about(real.add(const Duration(hours: 8))));
    // Para trás nunca é sono: alguém mudou a hora.
    device = real.subtract(const Duration(hours: 3));
    expect(clock.now(), about(real));
  });

  test('resposta demorada não acerta a hora, e diferença de um segundo não faz a hora pular', () {
    final clock = build()..check(real.add(const Duration(hours: 1)), roundTrip: const Duration(seconds: 9));
    expect(clock.checked, isFalse);
    clock.check(real, roundTrip: Duration.zero);
    final before = clock.now();
    clock.check(real.add(const Duration(seconds: 1)), roundTrip: Duration.zero);
    expect(clock.now(), before);
  });

  test('aberto sem internet: percebe o relógio antes do que já aconteceu; com a conferência, deixa de valer', () {
    device = real.subtract(const Duration(days: 1));
    final clock = build()..remember([null, real]);
    expect(clock.behindHistory, isTrue);
    expect(clock.now(), device);
    clock.check(real, roundTrip: Duration.zero);
    expect(clock.behindHistory, isFalse);
    expect(clock.wrong, isTrue);
  });

  test('a API lê a hora de qualquer resposta, até de recusa; cabeçalho ruim não atrapalha', () async {
    final seen = <DateTime>[];
    var date = 'Sat, 26 Dec 2026 12:00:00 GMT';
    var status = 200;
    final api = HttpTerminalApi(
      baseUrl: 'https://central.teste',
      client: MockClient((_) async => http.Response(jsonEncode({'code': 'FA306', 'challenge': 'x'}), status, headers: {'date': date})),
      onServerTime: (server, _) => seen.add(server),
    );
    expect(await api.challenge('t'), 'x');
    status = 401;
    await expectLater(api.challenge('t'), throwsA(isA<ApiException>()));
    expect(seen, [DateTime.utc(2026, 12, 26, 12), DateTime.utc(2026, 12, 26, 12)]);
    date = 'ontem';
    status = 200;
    expect(await api.challenge('t'), 'x');
    expect(seen, hasLength(2));
  });

  group('no caixa', () {
    late LocalDatabase database;
    late ServerClock clock;
    late PosController controller;

    setUp(() {
      database = seeded();
      addTearDown(database.close);
      clock = build();
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: clock.now),
        printer: FakePrinter.new,
        terminalNumber: () => 1,
        clock: clock.now,
      );
    });

    test('a venda é gravada e sobe com a hora do servidor; a conferência fica guardada', () async {
      device = real.add(const Duration(days: 2));
      watchServerClock(clock, database, null);
      clock.check(real, roundTrip: Duration.zero);
      expect(DateTime.parse(database.setting('server_time')!), about(real));
      await controller.login('3', '2468');
      controller.openShift(0);
      await controller.identifySeller('3', '2468');
      controller.scan('7890000000017');
      controller.startPayment();
      controller.skipInvoiceDocument();
      controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
      if (controller.paying) await controller.finish();
      expect(database.lastSaleAt, about(real));

      // Aberto depois, sem internet, com o relógio voltado: a última venda denuncia.
      device = real.subtract(const Duration(days: 30));
      final next = build();
      watchServerClock(next, database, null);
      expect(next.behindHistory, isTrue);
    });

    test('PIN bloqueado com o relógio adiantado: depois do acerto, espera só o prazo normal', () async {
      device = real.add(const Duration(days: 1));
      Future<void> enter(String pin, String code) => expectLater(
        controller.auth.verify('3', pin),
        throwsA(isA<PosException>().having((e) => e.code, 'code', code)),
      );
      for (var i = 1; i < maxPinFailures; i += 1) {
        await enter('0000', 'FA966');
      }
      await enter('0000', 'FA967');
      clock.check(real, roundTrip: Duration.zero);
      await enter('2468', 'FA967');
      pass(pinLockDuration + const Duration(seconds: 1));
      expect((await controller.auth.verify('3', '2468')).code, isNotNull);
    });

    testWidgets('a faixa aparece com a diferença, some no Entendi e volta se piorar', (tester) async {
      device = real.add(const Duration(minutes: 20));
      await tester.binding.setSurfaceSize(const Size(1600, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller, clock: clock)));
      final alert = find.byKey(const Key('clock-alert'));
      expect(alert, findsNothing);
      clock.check(real, roundTrip: Duration.zero);
      await tester.pump();
      expect(find.descendant(of: alert, matching: findTextContaining('20 minutos adiantado')), findsOneWidget);
      await tester.tap(find.byKey(const Key('clock-alert-seen')));
      await tester.pump();
      expect(alert, findsNothing);
      device = real.subtract(const Duration(hours: 3));
      clock.check(real, roundTrip: Duration.zero);
      await tester.pump();
      expect(find.descendant(of: alert, matching: findTextContaining('3 horas atrasado')), findsOneWidget);
      device = real;
      clock.check(real, roundTrip: Duration.zero);
      await tester.pump();
      expect(alert, findsNothing);
    });
  });
}
