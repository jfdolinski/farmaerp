import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:staff_app/api.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/push.dart';
import 'package:staff_app/schedule.dart';

import 'fakes.dart';

// Suri Equipe: Minha escala — os dias publicados pelo gerente, o aviso de escala publicada e a consulta à central.

Map<String, dynamic> workDay(String date, {int rest = 60, String at = '11:00'}) => {
  'date': date, 'branch_id': 'b1', 'branch_name': 'Loja Centro', 'kind': 'work', 'role_name': 'Balcão', 'shift_name': 'Manhã',
  'start_time': '08:00', 'end_time': '14:00', 'break_minutes': rest, 'break_start': rest > 0 ? at : null,
};
Map<String, dynamic> awayDay(String date, String kind) => {
  'date': date, 'branch_id': 'b1', 'branch_name': 'Loja Centro', 'kind': kind, 'role_name': null, 'shift_name': null,
  'start_time': null, 'end_time': null, 'break_minutes': 0, 'break_start': null,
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
    final shortcut = find.byKey(const Key('home-schedule'));
    await tester.scrollUntilVisible(shortcut, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
  }

  setUp(() {
    api = FakeApi();
    push = FakePush();
  });

  test('textos do dia: turno, intervalo, folga e a semana', () {
    expect(scheduleDayLabel('2026-12-14'), 'Segunda, 14/12');
    expect(scheduleDayLabel('2026-12-20'), 'Domingo, 20/12');
    expect([scheduleWeekStart('2026-12-20'), scheduleWeekStart('2026-12-21'), scheduleWeekStart('2027-01-01')], ['2026-12-14', '2026-12-21', '2026-12-28']);
    expect(scheduleDayTitle(workDay('2026-12-14')), 'Manhã · 08:00 às 14:00');
    expect(scheduleDayTitle({...workDay('2026-12-14'), 'shift_name': null}), '08:00 às 14:00');
    expect(scheduleDayDetail(workDay('2026-12-14')), 'Almoço de 60 min às 11:00 · Balcão · Loja Centro');
    expect(scheduleDayDetail(workDay('2026-12-14', rest: 15, at: '10:30')), 'Descanso de 15 min às 10:30 · Balcão · Loja Centro');
    expect(scheduleDayDetail(workDay('2026-12-14', rest: 0)), 'Balcão · Loja Centro');
    expect([scheduleDayTitle(awayDay('2026-12-15', 'off')), scheduleDayTitle(awayDay('2026-12-15', 'vacation')), scheduleDayTitle(awayDay('2026-12-15', 'sick'))],
        ['Folga', 'Férias', 'Atestado']);
    expect(scheduleDayDetail(awayDay('2026-12-15', 'off')), 'Loja Centro');
  });

  testWidgets('sem escala publicada, a tela explica que ela aparece quando o gerente publicar', (tester) async {
    await enter(tester);
    expect(find.byKey(const Key('schedule-empty')), findsOneWidget);
  });

  testWidgets('mostra os dias por semana, com hoje destacado, o almoço e a folga', (tester) async {
    api.scheduleData = {
      ...api.scheduleData,
      'days': [workDay('2026-12-14'), awayDay('2026-12-15', 'off'), workDay('2026-12-21', rest: 0)],
    };
    await enter(tester);
    expect(find.text('Semana de 14/12'), findsOneWidget);
    expect(find.text('Semana de 21/12'), findsOneWidget);
    expect(find.text('Segunda, 14/12 (hoje)'), findsOneWidget);
    expect(find.text('Manhã · 08:00 às 14:00\nAlmoço de 60 min às 11:00 · Balcão · Loja Centro'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('schedule-day-2026-12-15')), matching: find.text('Folga\nLoja Centro')), findsOneWidget);
    expect(find.text('Terça, 15/12'), findsOneWidget);
  });

  testWidgets('falha ao carregar mostra o erro com o código e deixa tentar de novo', (tester) async {
    api.scheduleError = const AppFailure('FA001', 'Não foi possível concluir a operação.', 'Tente novamente.');
    await enter(tester);
    expect(find.textContaining('Não foi possível concluir a operação.'), findsOneWidget);
    expect(find.byKey(const Key('schedule-empty')), findsNothing);
  });

  testWidgets('tocar no aviso de escala publicada abre a Minha escala', (tester) async {
    api.scheduleData = {...api.scheduleData, 'days': [workDay('2026-12-14')]};
    await enter(tester, open: false);
    push.taps.add(pushSchedule);
    await tester.pumpAndSettle();
    expect(find.byType(ScheduleScreen), findsOneWidget);
    expect(find.byKey(const Key('schedule-day-2026-12-14')), findsOneWidget);
  });

  test('a consulta à central pede os próximos 28 dias com a sessão', () async {
    final requests = <http.Request>[];
    final http_ = HttpStaffApi(
      baseUrl: 'https://api.exemplo',
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(jsonEncode({'days': [], 'today': '2026-12-14'}), 200, headers: {'content-type': 'application/json'});
      }),
    );
    expect((await http_.mySchedule('abc'))['today'], '2026-12-14');
    expect([requests.single.method, requests.single.url.toString(), requests.single.headers['Authorization']],
        ['GET', 'https://api.exemplo/schedule/mine?days=28', 'Bearer abc']);
  });
}
