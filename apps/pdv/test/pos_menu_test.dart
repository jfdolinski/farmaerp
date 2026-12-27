import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cash_test.dart' show seeded, synced;
import 'cash_test.dart' as base;
import 'menu_helper.dart';
import 'pos_test.dart' show FakePrinter, hashFor;

// Menu do PDV: botão flutuante embaixo à esquerda, que abre a tela com todas as opções.

void main() {
  late PosController controller;

  setUpAll(() async => base.pin = await hashFor('2468'));

  setUp(() {
    final database = seeded();
    addTearDown(database.close);
    final now = synced.add(const Duration(minutes: 5));
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      clock: () => now,
      webUrl: () async => 'https://retaguarda.teste/',
      openBrowser: (_) async => true,
    );
  });

  Future<void> show(WidgetTester tester, {Size size = const Size(1600, 900)}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: PosScreen(controller: controller, appVersion: '9.9.9', onDisplaySettings: () {}, onPrinterSettings: () {}),
    ));
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> sell(WidgetTester tester) async {
    await tester.runAsync(() => controller.login('3', '2468'));
    controller.openShift(10000);
    await tester.runAsync(() => controller.identifySeller('3', '2468'));
  }

  testWidgets('na entrada não aparece; na abertura do caixa, só o que já dá para usar', (tester) async {
    await show(tester);
    expect(find.byKey(const Key('menu-open')), findsNothing);
    await tester.runAsync(() => controller.login('3', '2468'));
    // O botão entra com a animação do Material: só aceita o toque quando ela termina.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await openMenu(tester);
    expect(find.byKey(const Key('menu-system')), findsOneWidget);
    expect(find.byKey(const Key('menu-service')), findsNothing);
    expect(find.byKey(const Key('menu-cash')), findsNothing);
    // Sair pelo rodapé: fecha o menu e volta para a entrada.
    await tester.tap(find.byKey(const Key('logout')));
    await tester.pumpAndSettle();
    expect(controller.operator, isNull);
    expect(find.byKey(const Key('pos-menu')), findsNothing);
  });

  testWidgets('embaixo à esquerda; os grupos na ordem, lado a lado, e nada na barra de cima', (tester) async {
    await sell(tester);
    await show(tester);
    final button = tester.getRect(find.byKey(const Key('menu-open')));
    expect(button.left, lessThan(40));
    expect(button.bottom, greaterThan(800));
    expect(button.bottom, lessThanOrEqualTo(tester.getRect(find.byKey(const Key('pos-status-bar'))).top));
    expect(find.descendant(of: find.byType(AppBar), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton)), findsNothing);
    await openMenu(tester);
    final places = [for (final group in ['service', 'cash', 'sales', 'system']) tester.getTopLeft(find.byKey(Key('menu-$group')))];
    expect(places.map((p) => p.dy).toSet(), hasLength(1));
    expect([for (var i = 1; i < places.length; i += 1) places[i].dx > places[i - 1].dx], everyElement(isTrue));
    expect(find.descendant(of: find.byKey(const Key('cash-withdrawal')), matching: find.text('F6')), findsOneWidget);
    // Escolher fecha o menu; o Esc da janela aberta volta para a venda, não para o menu.
    await tester.tap(find.byKey(const Key('cash-withdrawal')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pos-menu')), findsNothing);
    expect(find.byKey(const Key('cash-movement-dialog')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pdv-window')), findsNothing);
  });

  testWidgets('abrir e fechar o menu não tira o cursor do campo: o leitor continua lançando', (tester) async {
    await sell(tester);
    await show(tester);
    await openMenu(tester);
    await closeMenu(tester);
    expect(tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('scan-field')), matching: find.byType(EditableText))).focusNode.hasFocus, isTrue);
    tester.testTextInput.enterText('7890000000017');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.cart.lines, hasLength(1));
  });

  testWidgets('tela estreita: o botão não cobre o fechamento e os grupos descem', (tester) async {
    await sell(tester);
    await show(tester, size: const Size(880, 1500));
    final button = tester.getRect(find.byKey(const Key('menu-open')));
    expect(tester.getRect(find.byKey(const Key('pay'))).overlaps(button), isFalse);
    await openMenu(tester);
    expect(tester.getTopLeft(find.byKey(const Key('menu-system'))).dy, greaterThan(tester.getTopLeft(find.byKey(const Key('menu-service'))).dy));
    expect(tester.takeException(), isNull);
  });
}
