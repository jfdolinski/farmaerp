import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/format.dart';

import 'fakes.dart';

// Suri Equipe (Etapa 6, entrega 6): comparecimento por geolocalização.

void main() {
  late FakeApi api;
  late FakeLocator locator;

  Future<void> open(WidgetTester tester) async {
    final controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: locator,
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home-attendance')));
    await tester.pumpAndSettle();
  }

  Future<void> register(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('attendance-register')));
    await tester.pumpAndSettle();
  }

  setUp(() {
    api = FakeApi();
    locator = FakeLocator();
  });

  test('distância e hora', () {
    expect(meters(56.4), '56 m');
    expect(meters(999), '999 m');
    expect(meters(1234), '1,2 km');
    expect(clock('2026-12-04T13:05:00Z'), '10:05');
    expect(clock('x'), '');
  });

  testWidgets('a localização só é lida no toque; dentro do raio, registra e entra nas últimas presenças', (tester) async {
    await open(tester);
    expect(find.byKey(const Key('attendance-empty')), findsOneWidget);
    expect(locator.reads, 0);

    await register(tester);
    expect(locator.reads, 1);
    final sent = api.presences.single;
    expect(sent.fix, locator.fix);
    expect(sent.id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-7')));
    expect(find.text('Presença registrada na Loja Centro às 08:02.'), findsOneWidget);
    expect(find.text('04/12 08:02 · Loja Centro'), findsOneWidget);
    expect(find.byKey(const Key('attendance-empty')), findsNothing);
    expect(find.byKey(const Key('failure')), findsNothing);
  });

  testWidgets('fora do raio: avisa a distância até a filial e nada entra na lista', (tester) async {
    api.attendanceResult = {'status': 'outside', 'branchName': 'Loja Centro', 'distanceM': 560, 'radiusM': 100};
    await open(tester);
    await register(tester);
    expect(find.text('Você está fora da área da filial.'), findsOneWidget);
    expect(find.text('Código FA549'), findsOneWidget);
    expect(find.text('Você está a 560 m da Loja Centro. A presença vale até 100 m da filial.'), findsOneWidget);
    expect(find.byKey(const Key('attendance-result')), findsNothing);
    expect(find.byKey(const Key('attendance-empty')), findsOneWidget);

    // Chegou perto: o aviso some e a presença entra.
    api.attendanceResult = {'status': 'registered', 'branchName': 'Loja Centro', 'occurredAt': '2026-12-04T11:10:00Z', 'distanceM': 20};
    await register(tester);
    expect(find.byKey(const Key('failure')), findsNothing);
    expect(find.byKey(const Key('attendance-distance')), findsNothing);
    expect(find.text('Presença registrada na Loja Centro às 08:10.'), findsOneWidget);
  });

  testWidgets('sem permissão de localização, ou sem sinal, nada é enviado', (tester) async {
    locator.error = AppFailure.locationDenied;
    await open(tester);
    await register(tester);
    expect(find.text('O app não tem acesso à localização do celular.'), findsOneWidget);
    expect(find.text('Código FA554'), findsOneWidget);
    expect(api.presences, isEmpty);

    locator.error = AppFailure.locationFailed;
    await register(tester);
    expect(find.text('Não foi possível obter a localização do celular.'), findsOneWidget);
    expect(api.presences, isEmpty);
  });

  testWidgets('recusa da central (localização imprecisa ou simulada) aparece com o código', (tester) async {
    api.attendanceError = const AppFailure('FA551', 'A localização do celular está imprecisa.', 'Vá para um local aberto, espere alguns segundos e tente de novo.');
    await open(tester);
    await register(tester);
    expect(find.text('A localização do celular está imprecisa.'), findsOneWidget);
    expect(find.text('Código FA551'), findsOneWidget);
    expect(find.byKey(const Key('attendance-result')), findsNothing);
  });

  testWidgets('erro ao buscar as últimas presenças deixa tentar de novo, e o botão continua valendo', (tester) async {
    api.historyError = AppFailure.unavailable;
    await open(tester);
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
    api.historyError = null;
    api.attendance = {
      'entries': [
        {'id': 'p1', 'occurredAt': '2026-12-03T11:00:00Z', 'branchName': 'Loja Centro'},
      ],
    };
    await tester.tap(find.byKey(const Key('retry')));
    await tester.pumpAndSettle();
    expect(find.text('03/12 08:00 · Loja Centro'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('attendance-register'))).onPressed, isNotNull);
  });
}
