import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/profit_dot.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pos_test.dart' show FakePrinter, hashFor;

/// Cor da lucratividade do item no caixa: compara o preço à vista (com os descontos automáticos) com
/// o custo médio, pelas faixas da filial. Só a cor aparece; o custo e a margem, nunca.

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const clerkId = '019a0000-0000-7000-8000-00000000000e';
const blue = '019a0000-0000-7000-8000-000000000021';
const green = '019a0000-0000-7000-8000-000000000022';
const yellow = '019a0000-0000-7000-8000-000000000023';
const red = '019a0000-0000-7000-8000-000000000024';
const black = '019a0000-0000-7000-8000-000000000025';
const noCost = '019a0000-0000-7000-8000-000000000026';

final synced = DateTime.utc(2026, 12, 4, 13);
late String pin;

PullItem user(String id, int code, String name, {List<String> extra = const []}) => PullItem(type: 'user', id: id, data: {
  'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': ['sales.sell', ...extra],
  'limits': const <String, Object?>{}, 'pin_hash': pin,
});

/// Todo produto custa R$ 10 na prateleira; o custo médio é o que muda a cor.
PullItem product(String id, int code, String name, {num? cost}) => PullItem(type: 'product', id: id, data: {
  'code': code, 'name': name, 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': false,
  'average_cost': cost,
  'barcodes': [
    {'id': id.replaceFirst('-7000-', '-7001-'), 'code': '78900000000${code.toString().padLeft(2, '0')}', 'is_primary': true, 'fraction_quantity': null},
  ],
  'taxes': const [],
});

Map<String, dynamic> cashRule(num percent) => {
  'id': '019b0000-0000-7000-8000-000000000001', 'name': 'Dinheiro', 'kind': 'payment_method', 'level': 'store_default',
  'target_id': null, 'branch_id': null, 'percent': percent, 'buy_quantity': null, 'pay_quantity': null, 'min_quantity': null,
  'payment_method': 'cash', 'customer_group_id': null, 'agreement_id': null, 'min_total': null, 'coupon': null,
  'stacking': 'cumulative', 'valid_from': '2026-01-01T00:00:00Z', 'valid_to': null,
};

/// Faixas da loja: azul a partir de 40%, verde de 25%, amarelo de 10%.
LocalDatabase seeded({bool bands = true, String? profile, num? cashPercent}) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 6, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'fixed_seller_id': operatorId,
        'terminal_profile': ?profile,
        'profit_bands': bands ? {'blue': 40, 'green': 25, 'yellow': 10} : null,
      }),
      user(operatorId, 3, 'Operador Centro', extra: const ['pdv.profit_indicator']),
      user(clerkId, 4, 'Balconista Centro'),
      product(blue, 21, 'Vitamina Azul', cost: 6),
      product(green, 22, 'Dipirona Verde', cost: 7),
      product(yellow, 23, 'Soro Amarelo', cost: 8.5),
      product(red, 24, 'Fralda Vermelha', cost: 9.5),
      product(black, 25, 'Leite Preto', cost: 12),
      product(noCost, 26, 'Shampoo Sem Custo'),
      for (final id in [blue, green, yellow, red, black, noCost]) PullItem(type: 'stock', id: id, data: const {'quantity': 50, 'batches': []}),
      if (cashPercent != null) PullItem(type: 'discount_rule', id: '019b0000-0000-7000-8000-000000000001', data: cashRule(cashPercent)),
    ]),
    now: synced,
  );
  return database;
}

void main() {
  late LocalDatabase database;
  late PosController controller;
  final now = synced.add(const Duration(minutes: 5));

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  Future<void> start({bool bands = true, String? profile, num? cashPercent, String code = '3'}) async {
    database = seeded(bands: bands, profile: profile, cashPercent: cashPercent);
    final printer = FakePrinter();
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      clock: () => now,
    );
    await controller.login(code, '2468');
    controller.openShift(10000);
  }

  tearDown(() => database.close());

  void scanAll() {
    for (final code in [21, 22, 23, 24, 25, 26]) {
      controller.scan('78900000000$code');
    }
  }

  SaleProduct item(String id) => database.saleProductById(id)!;

  test('cada item ganha a cor da sua margem; sem custo, sem cor', () async {
    await start();
    expect(controller.showsProfit, isTrue);
    scanAll();
    expect(controller.lineProfitBands, ['blue', 'green', 'yellow', 'red', 'black', null]);
    // Antes de entrar na venda (a busca), a mesma cor.
    expect([for (final id in [blue, green, yellow, red, black, noCost]) controller.profitBandFor(item(id))],
        ['blue', 'green', 'yellow', 'red', 'black', null]);
  });

  test('o desconto dado no caixa muda a cor do item', () async {
    await start();
    controller.scan('7890000000022');
    expect(controller.lineProfitBands, ['green']);
    // R$ 10 com R$ 1,50 de desconto: 8,50 contra 7 de custo, 17,65% (amarelo).
    controller.cart.lines.single.setDiscount(150);
    expect(controller.lineProfitBands, ['yellow']);
    // Abaixo do custo: preto.
    controller.cart.lines.single.setDiscount(400);
    expect(controller.lineProfitBands, ['black']);
  });

  test('vale o preço à vista: o desconto de quem paga em dinheiro conta antes de escolher a forma', () async {
    // 20% em dinheiro: R$ 8 contra 7 de custo, 12,5% (amarelo), mesmo sem pagamento nenhum na venda.
    await start(cashPercent: 20);
    controller.scan('7890000000022');
    expect(controller.cart.payments, isEmpty);
    expect(controller.cart.lines.single.autoDiscountCents, 0);
    expect(controller.lineProfitBands, ['yellow']);
    expect(controller.profitBandFor(item(green)), 'yellow');
    expect(controller.profitBandFor(item(blue)), 'green');
  });

  test('quantidade maior não muda a cor: a conta é do item inteiro', () async {
    await start();
    controller.scan('7890000000023');
    controller.setQuantity(controller.cart.lines.single, 7000);
    expect(controller.lineProfitBands, ['yellow']);
  });

  test('sem a permissão, com a filial desligada ou no autoatendimento, não há cor', () async {
    await start(code: '4');
    scanAll();
    expect(controller.showsProfit, isFalse);
    expect(controller.lineProfitBands, List<String?>.filled(6, null));
    expect(controller.profitBandFor(item(blue)), isNull);
    database.close();

    await start(bands: false);
    scanAll();
    expect(controller.showsProfit, isFalse);
    expect(controller.lineProfitBands, List<String?>.filled(6, null));
    database.close();

    await start(profile: 'self_service');
    expect(controller.screen, 'self_service');
    expect(controller.showsProfit, isFalse);
  });

  testWidgets('tela: a bolinha aparece na linha da venda e na busca, sem custo nem margem', (tester) async {
    await tester.runAsync(start);
    controller.scan('7890000000021');
    controller.scan('7890000000025');
    controller.scan('7890000000026');
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pump();
    Color colorOf(String key) =>
        ((tester.widget<Container>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(Container))).decoration! as BoxDecoration).color)!;
    expect(colorOf('profit-0'), ProfitDot.colors['blue']);
    expect(colorOf('profit-1'), ProfitDot.colors['black']);
    String symbolOf(String key) => tester
        .widgetList<CustomPaint>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(CustomPaint)))
        .map((paint) => paint.painter)
        .whereType<ProfitSymbolPainter>()
        .single
        .band;
    expect(symbolOf('profit-0'), 'blue');
    expect(symbolOf('profit-1'), 'black');
    expect(find.byKey(const Key('profit-2')), findsNothing);
    // Nada de custo nem de percentual na tela.
    expect(find.textContaining('6,00'), findsNothing);
    expect(find.textContaining('12,00'), findsNothing);
    expect(find.textContaining('40%'), findsNothing);

    await tester.enterText(find.byKey(const Key('scan-field')), 'verde');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('product-results')), findsOneWidget);
    expect(colorOf('profit-result-22'), ProfitDot.colors['green']);
    await tester.binding.setSurfaceSize(null);
  });
}
