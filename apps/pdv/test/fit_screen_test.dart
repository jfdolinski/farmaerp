import 'package:farmaerp_pdv/ui/fit_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Tela pequena: o PDV é montado no tamanho de referência e reduzido por igual; telas grandes não mudam.
void main() {
  test('redução pela menor proporção, com limite', () {
    expect(FitScreen.scaleFor(const Size(1920, 1080)), 1);
    expect(FitScreen.scaleFor(const Size(1600, 900)), 1);
    expect(FitScreen.scaleFor(const Size(1366, 768)), closeTo(768 / 900, 0.0001));
    expect(FitScreen.scaleFor(const Size(1280, 1024)), 0.8);
    expect(FitScreen.scaleFor(const Size(640, 480)), FitScreen.minScale);
  });

  Future<(Size, int Function())> open(WidgetTester tester, Size screen) async {
    tester.view.physicalSize = screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Size? seen;
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => FitScreen(child: child!),
      home: Builder(
        builder: (context) {
          seen = MediaQuery.sizeOf(context);
          return Scaffold(
            body: Align(
              alignment: Alignment.bottomRight,
              child: TextButton(onPressed: () => taps += 1, child: const Text('Salvar')),
            ),
          );
        },
      ),
    ));
    return (seen!, () => taps);
  }

  testWidgets('1366×768: as telas veem 1600×900 e o clique acerta o botão no canto', (tester) async {
    final (size, taps) = await open(tester, const Size(1366, 768));
    expect(size.width, closeTo(1600.6, 1));
    expect(size.height, closeTo(900, 0.5));
    // O botão no canto de baixo cabe na tela de verdade.
    final corner = tester.getBottomRight(find.text('Salvar'));
    expect(corner.dx, lessThanOrEqualTo(1366));
    expect(corner.dy, lessThanOrEqualTo(768));
    await tester.tap(find.text('Salvar'));
    expect(taps(), 1);
  });

  testWidgets('tela grande: nada muda', (tester) async {
    final (size, _) = await open(tester, const Size(1920, 1080));
    expect(size, const Size(1920, 1080));
  });
}
