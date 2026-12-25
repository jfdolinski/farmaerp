import 'package:flutter/material.dart';

import 'attendance.dart';
import 'calls.dart';
import 'counting.dart';
import 'receiving.dart';
import 'releases.dart';
import 'sales_alerts.dart';
import 'schedule.dart';
import 'screens.dart';
import 'support.dart';
import 'tasks.dart';

/// Código fixo de cada tela, para o uso do sistema (Plataforma). O nome fica na retaguarda, em
/// plataforma/uso/screens.ts, e o teste de lá confere com esta lista.
String? screenCode(Widget screen) => switch (screen) {
  TargetsScreen() => 'metas',
  CommissionsScreen() => 'comissoes',
  StatementScreen() => 'extrato-comissoes',
  AttendanceScreen() => 'comparecimento',
  TasksScreen() => 'tarefas',
  TaskScreen() => 'tarefa',
  TaskRankingScreen() => 'ranking-tarefas',
  ScheduleScreen() => 'escala',
  SalesAlertsScreen() => 'alertas-vendas',
  ReceivingScreen() => 'receber-notas',
  CountingScreen() => 'contagem',
  SampleCountScreen() => 'contagem-amostra',
  SupportScreen() => 'suporte',
  CallScreen() => 'chamada',
  ReleasesScreen() => 'liberacoes',
  _ => null,
};

/// Rota de uma tela do app, já com o código dela para a contagem.
MaterialPageRoute<T> screenRoute<T>(Widget screen) =>
    MaterialPageRoute<T>(settings: RouteSettings(name: screenCode(screen)), builder: (_) => screen);

/// Avisa cada tela aberta, só com o código.
class UsageObserver extends NavigatorObserver {
  UsageObserver(this.count);

  final void Function(String screen) count;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final name = route.settings.name;
    if (name != null && !name.startsWith('/')) count(name);
  }
}
