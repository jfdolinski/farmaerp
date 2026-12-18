import 'dart:ui' show AppExitResponse;

import 'package:farmaerp_pdv/ui/exit_confirmation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(home: ExitConfirmation(child: Scaffold(body: SizedBox.expand()))));
  }

  /// Pede para fechar (o X da janela) e espera a pergunta aparecer.
  Future<Future<AppExitResponse>> requestExit(WidgetTester tester) async {
    final answer = tester.binding.handleRequestAppExit();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('exit-ask')), findsOneWidget);
    return answer;
  }

  testWidgets('o X pergunta antes de fechar, e o Enter cai no Cancelar', (tester) async {
    await open(tester);
    final answer = await requestExit(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    // A janela termina de fechar.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(await answer, AppExitResponse.cancel);
    expect(find.byKey(const Key('exit-ask')), findsNothing);
  });

  testWidgets('o botão Fechar o PDV fecha', (tester) async {
    await open(tester);
    final answer = await requestExit(tester);
    await tester.tap(find.byKey(const Key('exit-confirm')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(await answer, AppExitResponse.exit);
  });

  testWidgets('Esc mantém o PDV aberto, e a pergunta volta no próximo X', (tester) async {
    await open(tester);
    final answer = await requestExit(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    // A janela termina de fechar.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(await answer, AppExitResponse.cancel);
    expect(find.byKey(const Key('exit-ask')), findsNothing);
    final again = await requestExit(tester);
    await tester.tap(find.byKey(const Key('exit-cancel')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(await again, AppExitResponse.cancel);
  });

  testWidgets('com a pergunta aberta, outro X não abre a segunda', (tester) async {
    await open(tester);
    final answer = await requestExit(tester);
    expect(await tester.binding.handleRequestAppExit(), AppExitResponse.cancel);
    await tester.pump();
    expect(find.byKey(const Key('exit-ask')), findsOneWidget);
    await tester.tap(find.byKey(const Key('exit-cancel')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(await answer, AppExitResponse.cancel);
  });
}
