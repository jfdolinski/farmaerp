import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart' show DisplayPhase;
import 'package:farmaerp_pdv/core/screen_usage.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'discard_test.dart' as base show pin, seeded, synced;
import 'pos_test.dart' show FakePrinter, hashFor;

// Uso do sistema: o PDV junta as telas abertas e manda um resumo, só com o código da tela.

void main() {
  late LocalDatabase database;
  late DateTime now;

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });
  setUp(() {
    now = base.synced.add(const Duration(minutes: 5));
    database = base.seeded('cashier');
  });
  tearDown(() => database.close());

  PosController open() => PosController(
    database: database,
    auth: PosAuth(database: database, clock: () => now),
    printer: () => FakePrinter(),
    terminalNumber: () => 1,
    clock: () => now,
  );

  /// Põe o resumo na fila e devolve {aplicativo/tela: vezes}.
  Map<String, int> sent() {
    database.enqueueScreenUsage(now: now, every: Duration.zero);
    final counts = <String, int>{};
    for (final row in database.debugSelect("SELECT payload FROM outbox WHERE kind = 'screen_usage' ORDER BY sequence")) {
      for (final item in (jsonDecode(row['payload'] as String) as Map<String, dynamic>)['items'] as List<dynamic>) {
        final key = '${item['app']}/${item['screen']}';
        counts[key] = (counts[key] ?? 0) + (item['count'] as int);
      }
    }
    return counts;
  }

  test('conta a tela de fundo quando muda e o pagamento a cada vez; de um dia para o outro conta de novo', () async {
    final pos = open();
    final usage = ScreenUsage(database: database, pos: pos, clock: () => now)..start();
    addTearDown(usage.dispose);
    await pos.login('3', '2468');
    pos.openShift(0);
    await pos.identifySeller('6');
    pos.scan('7890000000017');
    pos.scan('7890000000017');
    pos.startPayment();
    expect(sent(), {'pdv/entrada': 1, 'pdv/abertura-caixa': 1, 'pdv/caixa': 1, 'pdv/pagamento': 1});

    now = now.add(const Duration(days: 1));
    pos.notifyListeners(); // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    expect(sent()['pdv/caixa'], 2);
  });

  test('a etapa da tela do cliente conta só quando muda', () {
    final usage = ScreenUsage(database: database, pos: open(), clock: () => now);
    addTearDown(usage.dispose);
    for (final phase in [DisplayPhase.idle, DisplayPhase.sale, DisplayPhase.sale, DisplayPhase.paying, DisplayPhase.done, DisplayPhase.idle]) {
      usage.displayed(phase);
    }
    expect(sent(), {'pdv/entrada': 1, 'display/espera': 2, 'display/venda': 1, 'display/pagamento': 1, 'display/concluida': 1});
  });

  test('o resumo espera 30 minutos, junta as repetidas e não conta como pendência de outro terminal', () {
    database.countScreen(app: 'pdv', screen: 'clientes', userId: null, now: now);
    database.countScreen(app: 'pdv', screen: 'clientes', userId: null, now: now.add(const Duration(minutes: 1)));
    expect(database.enqueueScreenUsage(now: now.add(const Duration(minutes: 29))), isFalse);
    expect(database.enqueueScreenUsage(now: now.add(const Duration(minutes: 30))), isTrue);
    expect(database.enqueueScreenUsage(now: now.add(const Duration(hours: 5))), isFalse);
    final payload = jsonDecode(database.debugSelect("SELECT payload FROM outbox WHERE kind = 'screen_usage'").single['payload'] as String);
    expect(payload, {
      'items': [
        {'app': 'pdv', 'screen': 'clientes', 'user_id': null, 'count': 2, 'last': now.add(const Duration(minutes: 1)).toUtc().toIso8601String()},
      ],
    });
  });

  testWidgets('a janela com nome conta ao abrir; a pergunta sem nome, não', (tester) async {
    final usage = ScreenUsage(database: database, pos: open(), clock: () => now);
    addTearDown(usage.dispose);
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [usage],
      home: Builder(builder: (inner) {
        context = inner;
        return const SizedBox();
      }),
    ));
    for (final settings in [const RouteSettings(name: 'desconto'), null]) {
      showDialog<void>(context: context, routeSettings: settings, builder: (_) => const Text('janela')).ignore();
      await tester.pumpAndSettle();
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
    }
    expect(sent(), {'pdv/entrada': 1, 'pdv/desconto': 1});
  });

  test('toda janela nova tem nome para a contagem, ou está na lista das perguntas', () {
    // Perguntas de sim ou não e ajustes dentro de outra janela: não são telas.
    const questions = {
      'Imprimir o cupom?', 'Fechar o PDV?', '_QuantityDialog', '_TableLayoutDialog',
    };
    final missing = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      final code = file.readAsStringSync();
      for (final match in RegExp(r'showDialog(<[^\n]*?>)?\(').allMatches(code)) {
        final call = code.substring(match.start, (match.start + 700).clamp(0, code.length));
        final head = call.substring(0, call.indexOf('builder:'));
        if (!head.contains('routeSettings:') && !questions.any(call.contains)) missing.add('${file.path}: ${head.replaceAll(RegExp(r'\s+'), ' ')}');
      }
    }
    expect(missing, isEmpty);
  });
}
