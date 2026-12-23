import 'package:farmaerp_pdv/ui/edge_to_edge.dart';
import 'package:farmaerp_pdv/ui/fit_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('celular com câmera na tela: o PDV vai de borda a borda e o teclado continua contando', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(2340, 1080);
    tester.view.devicePixelRatio = 2.6;
    tester.view.padding = const FakeViewPadding(left: 103);
    tester.view.viewPadding = const FakeViewPadding(left: 103);
    tester.view.viewInsets = const FakeViewPadding(bottom: 520);
    late MediaQueryData seen;
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => EdgeToEdge(child: FitScreen(child: child!)),
      home: Scaffold(
        body: SafeArea(
          child: Builder(builder: (context) {
            seen = MediaQuery.of(context);
            return const SizedBox.expand(key: Key('tela'));
          }),
        ),
      ),
    ));
    expect(tester.getTopLeft(find.byKey(const Key('tela'))), Offset.zero);
    expect(tester.getTopRight(find.byKey(const Key('tela'))).dx, closeTo(900, 0.5));
    expect(seen.viewPadding, EdgeInsets.zero);
    // O teclado cobre 200 dos 415 pontos de altura: o corpo da tela encolhe.
    expect(tester.getBottomLeft(find.byKey(const Key('tela'))).dy, closeTo(1080 / 2.6 - 200, 1));
  });
}
