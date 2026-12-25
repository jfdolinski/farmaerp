import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';

import 'fakes.dart';

// Uso do sistema: cada tela aberta conta uma vez, só com o código, e nunca atrapalha a pessoa.

void main() {
  late FakeApi api;

  Future<void> enter(WidgetTester tester) async {
    final controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      media: FakeMedia(),
      push: FakePush(),
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    final shortcut = find.byKey(const Key('home-schedule'));
    await tester.scrollUntilVisible(shortcut, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
  }

  setUp(() => api = FakeApi());

  testWidgets('conta o início e a tela aberta', (tester) async {
    await enter(tester);
    expect(api.screens, ['inicio', 'escala']);
  });

  testWidgets('sem internet ou com a sessão recusada, a tela segue igual', (tester) async {
    api.screenError = AppFailure.unavailable;
    await enter(tester);
    expect(find.text('Minha escala'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  test('toda tela é aberta por screenRoute, que leva o código dela', () {
    for (final file in Directory('lib').listSync().whereType<File>()) {
      final code = file.readAsStringSync();
      final direct = RegExp(r'MaterialPageRoute').allMatches(code).length;
      // usage.dart monta a rota; app.dart tem só a base, que é o início.
      final allowed = file.path.endsWith('usage.dart') ? 2 : file.path.endsWith('app.dart') ? 1 : 0;
      expect(direct, lessThanOrEqualTo(allowed), reason: file.path);
    }
  });
}
