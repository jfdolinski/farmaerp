import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/counting.dart';
import 'package:staff_app/errors.dart';

import 'fakes.dart';

// Suri Equipe: contagem por amostra com câmera, leitor ou teclado, sem mostrar o saldo.

const closed = AppFailure('FA576', 'Esta contagem já foi conferida.', 'Ela não pode mais ser alterada. Se precisar, agende uma nova contagem.');

Map<String, dynamic> sample() => {
  'counts': [
    {
      'id': 'count-1', 'name': 'Contagem da semana', 'branchName': 'Loja Centro', 'dueOn': '2026-12-06',
      'items': [
        {'id': 'item-1', 'code': 101, 'name': 'Dipirona 500mg', 'countedQuantity': null, 'barcodes': ['7891000000011', '7891000000012']},
        {'id': 'item-2', 'code': 102, 'name': 'Shampoo 200ml', 'countedQuantity': null, 'barcodes': ['7891000000029']},
        {'id': 'item-3', 'code': 103, 'name': 'Algodão a granel', 'countedQuantity': null, 'barcodes': <String>[]},
      ],
    },
  ],
};

void main() {
  late FakeApi api;
  void Function(String code)? scan;

  Future<void> enter(WidgetTester tester) async {
    final controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      scanner: (context, onCode) {
        scan = onCode;
        return const Text('câmera de teste');
      },
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    final shortcut = find.byKey(const Key('home-counting'));
    if (shortcut.evaluate().isEmpty) return;
    await tester.scrollUntilVisible(shortcut, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
  }

  Future<void> openCount(WidgetTester tester) async {
    await enter(tester);
    await tester.tap(find.byKey(const Key('counting-count-1')));
    await tester.pumpAndSettle();
  }

  Future<void> quantity(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const Key('count-quantity')), text);
    await tester.pump();
    await tester.tap(find.byKey(const Key('count-quantity-ok')));
    await tester.pumpAndSettle();
  }

  TextField codeField(WidgetTester tester) => tester.widget<TextField>(find.byKey(const Key('count-code')));

  setUp(() {
    api = FakeApi()
      ..permissions = const ['stock.sample_count']
      ..sampleCountsData = sample();
    scan = null;
  });

  test('a quantidade aceita vírgula ou ponto, até três casas', () {
    expect(parseQuantity('12'), 12);
    expect(parseQuantity('2,5'), 2.5);
    expect(parseQuantity(' 0.125 '), 0.125);
    expect(parseQuantity('0'), 0);
    expect(parseQuantity(''), isNull);
    expect(parseQuantity('1,2345'), isNull);
    expect(parseQuantity('-1'), isNull);
    expect(parseQuantity('1,2,3'), isNull);
  });

  testWidgets('o atalho só aparece para quem conta; sem contagem, avisa', (tester) async {
    api.permissions = const [];
    await enter(tester);
    expect(find.byKey(const Key('home-counting')), findsNothing);
    api
      ..permissions = const ['stock.sample_count']
      ..sampleCountsData = {'counts': []};
    await enter(tester);
    expect(find.byKey(const Key('counting-empty')), findsOneWidget);
  });

  testWidgets('o campo do código não abre o teclado sozinho; o ícone chama o teclado numérico', (tester) async {
    await openCount(tester);
    expect(find.text('Loja Centro · 0 de 3 contados'), findsOneWidget);
    expect(codeField(tester).keyboardType, TextInputType.none);
    expect(codeField(tester).autofocus, isTrue);
    await tester.tap(find.byKey(const Key('count-keyboard')));
    await tester.pumpAndSettle();
    expect(codeField(tester).keyboardType, TextInputType.number);
    await tester.tap(find.byKey(const Key('count-keyboard')));
    await tester.pumpAndSettle();
    expect(codeField(tester).keyboardType, TextInputType.none);
    // A tela não mostra saldo nenhum.
    expect(find.textContaining('Saldo'), findsNothing);
  });

  testWidgets('leitor ou teclado: acha o produto pelo código de barras e lança a quantidade', (tester) async {
    await openCount(tester);
    // O leitor digita o código e manda o Enter.
    await tester.enterText(find.byKey(const Key('count-code')), '7891000000012');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('Quantos há na prateleira e no estoque da loja?'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('count-quantity-ok'))).onPressed, isNull);
    await quantity(tester, '12');
    expect(api.counted.single, (itemId: 'item-1', quantity: 12));
    expect(find.text('Dipirona 500mg: 12 contado.'), findsOneWidget);
    expect(find.text('Loja Centro · 1 de 3 contados'), findsOneWidget);
    expect(codeField(tester).controller!.text, isEmpty);

    // Código que não é desta contagem.
    await tester.enterText(find.byKey(const Key('count-code')), '7899999999999');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('O código 7899999999999 não é de um produto desta contagem.'), findsOneWidget);
    expect(api.counted, hasLength(1));

    // Corrigir um já contado, tocando nele.
    await tester.tap(find.byKey(const Key('count-item-item-1')));
    await tester.pumpAndSettle();
    expect(find.text('Você já contou 12. Informe a quantidade certa.'), findsOneWidget);
    await quantity(tester, '11');
    expect(api.counted.last, (itemId: 'item-1', quantity: 11));
  });

  testWidgets('câmera: lê em sequência, e a contagem termina quando o último é contado', (tester) async {
    await openCount(tester);
    await tester.tap(find.byKey(const Key('count-scan')));
    await tester.pumpAndSettle();
    expect(find.text('câmera de teste'), findsOneWidget);
    scan!('7891000000029');
    await tester.pumpAndSettle();
    await quantity(tester, '2,5');
    expect(api.counted.single, (itemId: 'item-2', quantity: 2.5));
    // A câmera continua aberta para o próximo produto.
    expect(find.text('câmera de teste'), findsOneWidget);
    scan!('7891000000011');
    await tester.pumpAndSettle();
    await quantity(tester, '0');
    // Produto sem código de barras: toca na lista (ou digita o código do produto).
    await tester.enterText(find.byKey(const Key('count-code')), '103');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await quantity(tester, '4');
    expect(api.counted.map((c) => c.itemId), ['item-2', 'item-1', 'item-3']);
    expect(find.byKey(const Key('count-done')), findsOneWidget);
    expect(find.text('câmera de teste'), findsNothing);
    expect(find.text('Loja Centro · 3 de 3 contados'), findsOneWidget);
    // Voltando, a contagem saiu da lista.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('counting-empty')), findsOneWidget);
  });

  testWidgets('erro da central aparece e o item continua por contar', (tester) async {
    api.countError = closed;
    await openCount(tester);
    await tester.tap(find.byKey(const Key('count-item-item-2')));
    await tester.pumpAndSettle();
    await quantity(tester, '3');
    expect(find.text('Esta contagem já foi conferida.'), findsOneWidget);
    expect(find.text('Loja Centro · 0 de 3 contados'), findsOneWidget);
  });
}
