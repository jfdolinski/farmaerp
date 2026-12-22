import 'package:farmaerp_pdv/ui/line_detail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Detalhe do item na venda: alertas invertidos (letra branca em fundo preto).
void main() {
  Widget host(LineDetail detail) => MaterialApp(home: Scaffold(body: SizedBox(width: 260, child: detail)));

  List<TextSpan> spans(WidgetTester tester) =>
      (tester.widget<Text>(find.byType(Text)).textSpan! as TextSpan).children!.cast<TextSpan>();

  testWidgets('o texto de sempre fica normal e cada alerta vem em branco sobre preto, em caixa alta', (tester) async {
    await tester.pumpWidget(host(const LineDetail(
      parts: ['1 × R\$ 15,99', 'Vendedor: Ana'],
      alerts: ['Promoção Babymed: -R\$ 1,47', 'Estoque negativo liberado por Wagner'],
    )));
    final all = spans(tester);
    expect(all.first.text, '1 × R\$ 15,99 · VENDEDOR: ANA');
    expect(all.first.style, isNull);
    final alerts = [for (final span in all) if (span.style == LineDetail.alertStyle) span.text!.trim()];
    expect(alerts, ['PROMOÇÃO BABYMED: -R\$ 1,47', 'ESTOQUE NEGATIVO LIBERADO POR WAGNER']);
    expect(LineDetail.alertStyle.color, const Color(0xFFFFFFFF));
    expect(LineDetail.alertStyle.backgroundColor, const Color(0xFF000000));
    // Quem procura o texto na tela continua achando, alerta incluído.
    expect(find.textContaining('LIBERADO POR WAGNER'), findsOneWidget);
  });

  testWidgets('sem alerta, nada invertido; alerta longo quebra a linha sem estourar', (tester) async {
    await tester.pumpWidget(host(const LineDetail(parts: ['2 × R\$ 4,00'])));
    expect(spans(tester).where((span) => span.style == LineDetail.alertStyle), isEmpty);
    await tester.pumpWidget(host(LineDetail(parts: const ['1 × R\$ 9,90'], alerts: ['Sem estoque ${'muito longo ' * 8}'])));
    expect(tester.takeException(), isNull);
  });
}
