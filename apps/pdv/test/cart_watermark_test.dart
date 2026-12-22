import 'package:farmaerp_pdv/ui/cart_watermark.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Carrinho em marca d'água atrás dos itens da venda.
void main() {
  // Estes testes olham a queda das caixinhas: liga de volta o que o flutter_test_config.dart desliga.
  setUp(() => TestWidgetsFlutterBinding.instance.platformDispatcher.clearAccessibilityFeaturesTestValue());

  Widget host(int count, {bool reduce = false}) => MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: reduce),
      child: Scaffold(body: SizedBox(width: 300, height: 250, child: CartWatermark(count: count))),
    ),
  );

  CartWatermarkPainter painter(WidgetTester tester) =>
      tester.widget<CustomPaint>(find.byKey(const Key('cart-watermark'))).painter! as CartWatermarkPainter;

  testWidgets('venda vazia: o carrinho aparece sem caixinhas; com o primeiro produto, cai a primeira', (tester) async {
    await tester.pumpWidget(host(0));
    expect(find.byType(AnimatedOpacity), findsNothing);
    expect(painter(tester).boxes, 0);
    // Desenhado mesmo sem produto: a armação do cesto está na tela.
    expect(find.byKey(const Key('cart-watermark')), paints..path()..line());
    await tester.pumpWidget(host(1));
    expect(painter(tester).boxes, 1);
    // A caixinha cai e assenta.
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pumpAndSettle();
    expect(painter(tester).drop.value, 1);
  });

  testWidgets('uma caixinha por item: tirar um item tira uma; enche até 24', (tester) async {
    await tester.pumpWidget(host(3));
    expect(painter(tester).boxes, 3);
    await tester.pumpWidget(host(2));
    expect(painter(tester).boxes, 2);
    await tester.pumpWidget(host(30));
    await tester.pumpAndSettle();
    expect(painter(tester).boxes, CartWatermark.maxBoxes);
    // Passar de 24 não anima mais nada.
    await tester.pumpWidget(host(31));
    expect(tester.hasRunningAnimations, isFalse);
    await tester.pumpWidget(host(0));
    expect(painter(tester).boxes, 0);
  });

  testWidgets('PDV reaberto com venda em andamento: o carrinho já aparece cheio, sem animar', (tester) async {
    await tester.pumpWidget(host(5));
    expect(painter(tester).boxes, 5);
    expect(painter(tester).drop.value, 1);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('com "Mostrar animações" desligado no sistema, as caixinhas aparecem na hora', (tester) async {
    await tester.pumpWidget(host(0, reduce: true));
    await tester.pumpWidget(host(4, reduce: true));
    expect(painter(tester).boxes, 4);
    expect(painter(tester).drop.value, 1);
    expect(tester.hasRunningAnimations, isFalse);
  });

  test('as caixinhas assentam dentro do cesto, sem passar da borda de cima', () {
    for (var i = 0; i < CartWatermark.maxBoxes; i += 1) {
      final rect = CartWatermarkPainter.boxRect(i);
      expect(rect.top, greaterThanOrEqualTo(64), reason: 'caixinha $i');
      expect(rect.bottom, lessThanOrEqualTo(166), reason: 'caixinha $i');
      expect(rect.left, greaterThanOrEqualTo(76), reason: 'caixinha $i');
      expect(rect.right, lessThanOrEqualTo(282), reason: 'caixinha $i');
    }
  });

  testWidgets('não recebe toque: o que está embaixo continua clicável', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 300,
          height: 250,
          child: Stack(children: [
            Positioned.fill(child: TextButton(onPressed: () => taps += 1, child: const Text('linha'))),
            const Positioned.fill(child: CartWatermark(count: 3)),
          ]),
        ),
      ),
    ));
    await tester.tap(find.text('linha'));
    expect(taps, 1);
  });
}
