import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:staff_app/api.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/push.dart';
import 'package:staff_app/sales_alerts.dart';

import 'fakes.dart';

// Suri Equipe: Alertas de vendas — filiais vendendo abaixo do normal para o horário, o aviso e a consulta à central.

Map<String, dynamic> alert(String id, String day, {num soFar = 20, num expected = 100, num pct = -80}) => {
  'id': id, 'branch_id': 'b1', 'branch': 'LOJA CENTRO', 'day': day, 'hour': 15, 'so_far': soFar, 'expected': expected, 'pct': pct,
};

void main() {
  late FakeApi api;
  late FakePush push;

  Future<void> enter(WidgetTester tester, {bool open = true}) async {
    final controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      media: FakeMedia(),
      push: push,
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    if (!open) return;
    final shortcut = find.byKey(const Key('home-sales-alerts'));
    await tester.scrollUntilVisible(shortcut, 200, scrollable: find.byType(Scrollable).first);
    // O atalho pode parar rente à borda da tela: traz para dentro antes de tocar.
    await tester.ensureVisible(shortcut);
    await tester.pumpAndSettle();
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
  }

  setUp(() {
    api = FakeApi()..permissions = const ['sales.view'];
    push = FakePush();
  });

  test('textos do alerta: quanto vendeu, o normal e a distância', () {
    expect(salesAlertDetail(alert('a1', '2026-12-14')), 'R\$ 20,00 até as 15h, contra R\$ 100,00 de um dia igual');
    // Com o clima do dia: só fala da chuva quando choveu de fato.
    expect(salesAlertDetail({...alert('a1', '2026-12-14'), 'rain_mm': 22.4, 'temp_max': 19.5}), 'R\$ 20,00 até as 15h, contra R\$ 100,00 de um dia igual. Choveu 22 mm no dia');
    expect(salesAlertDetail({...alert('a1', '2026-12-14'), 'rain_mm': 0.2, 'temp_max': 30}), 'R\$ 20,00 até as 15h, contra R\$ 100,00 de um dia igual');
    expect(salesAlertDetail({...alert('a1', '2026-12-14'), 'rain_mm': null}), 'R\$ 20,00 até as 15h, contra R\$ 100,00 de um dia igual');
    expect(salesAlertGap(alert('a1', '2026-12-14')), '80% abaixo do normal');
    expect(salesAlertGap(alert('a1', '2026-12-14', pct: -33.3)), '33,3% abaixo do normal');
  });

  testWidgets('sem alerta, a tela explica quando ele aparece', (tester) async {
    await enter(tester);
    expect(find.byKey(const Key('sales-alerts-empty')), findsOneWidget);
  });

  testWidgets('quem não vê as vendas não tem o atalho', (tester) async {
    api.permissions = const [];
    await enter(tester, open: false);
    expect(find.byKey(const Key('home-sales-alerts'), skipOffstage: false), findsNothing);
  });

  testWidgets('mostra os alertas com a filial, o dia e os valores; o de hoje destacado', (tester) async {
    api.salesAlertsData = {
      'today': '2026-12-14',
      'alerts': [alert('a1', '2026-12-14'), alert('a2', '2026-12-12', soFar: 700, expected: 1000, pct: -30)],
    };
    await enter(tester);
    expect(find.text('LOJA CENTRO · Segunda, 14/12 (hoje)'), findsOneWidget);
    expect(find.text('80% abaixo do normal\nR\$ 20,00 até as 15h, contra R\$ 100,00 de um dia igual'), findsOneWidget);
    expect(find.text('LOJA CENTRO · Sábado, 12/12'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('sales-alert-a2')), matching: find.textContaining('30% abaixo do normal')), findsOneWidget);
  });

  testWidgets('falha ao carregar mostra o erro com o código e deixa tentar de novo', (tester) async {
    api.salesAlertsError = const AppFailure('FA001', 'Não foi possível concluir a operação.', 'Tente novamente.');
    await enter(tester);
    expect(find.textContaining('Não foi possível concluir a operação.'), findsOneWidget);
    expect(find.byKey(const Key('sales-alerts-empty')), findsNothing);
  });

  testWidgets('tocar no aviso de vendas abaixo do normal abre os alertas', (tester) async {
    api.salesAlertsData = {'today': '2026-12-14', 'alerts': [alert('a1', '2026-12-14')]};
    await enter(tester, open: false);
    push.taps.add(pushSalesAlert);
    await tester.pumpAndSettle();
    expect(find.byType(SalesAlertsScreen), findsOneWidget);
    expect(find.byKey(const Key('sales-alert-a1')), findsOneWidget);
  });

  test('a consulta à central pede os alertas com a sessão', () async {
    final requests = <http.Request>[];
    final http_ = HttpStaffApi(
      baseUrl: 'https://api.exemplo',
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(jsonEncode({'alerts': [], 'today': '2026-12-14'}), 200, headers: {'content-type': 'application/json'});
      }),
    );
    expect((await http_.mySalesAlerts('abc'))['today'], '2026-12-14');
    expect([requests.single.method, requests.single.url.toString(), requests.single.headers['Authorization']],
        ['GET', 'https://api.exemplo/sales-alerts/mine', 'Bearer abc']);
  });
}
