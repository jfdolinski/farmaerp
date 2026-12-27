import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Abre o menu do PDV pelo botão flutuante. Com ele já aberto, não faz nada.
Future<void> openMenu(WidgetTester tester) async {
  if (find.byKey(const Key('pos-menu')).evaluate().isNotEmpty) return;
  await tester.tap(find.byKey(const Key('menu-open')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Fecha o menu pelo X.
Future<void> closeMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('pdv-window-close')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Opção do menu já aberto, para conferir se está apagada.
OutlinedButton menuItem(WidgetTester tester, String item) => tester.widget<OutlinedButton>(find.byKey(Key(item)));
