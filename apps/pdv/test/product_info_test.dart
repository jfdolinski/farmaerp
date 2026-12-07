import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/product_info.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:farmaerp_pdv/ui/pdv_report.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'discounts_test.dart' show branchId, dipirona, operatorId, product, rule, soro;
import 'pos_test.dart' show FakePrinter, hashFor;

// Informações do produto no caixa: preço, oferta (motor de descontos), custo médio (só quem vê
// compras) e estoque em cartões; cadastro, códigos de barras e lotes em tabelas.

const promotionId = '019b0000-0000-7000-8000-000000000009';
const buyerId = '019a0000-0000-7000-8000-000000000019';
const watcherId = '019a0000-0000-7000-8000-00000000001a';

LocalDatabase seeded(String pin, {String profile = 'cashier'}) {
  final database = LocalDatabase.inMemory();
  final withCost = product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', 10, {'id': dipirona, 'manufacturer_id': 'M1'});
  database.applyPage(
    PullPage(format: 4, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'terminal_profile': profile,
      }),
      PullItem(type: 'user', id: operatorId, data: {
        'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [], 'permissions': const ['sales.sell'],
        'limits': const {}, 'pin_hash': pin,
      }),
      PullItem(type: 'user', id: buyerId, data: {
        'code': 8, 'name': 'Comprador Centro', 'is_admin': false, 'roles': const [], 'permissions': const ['sales.sell', 'purchases.view'],
        'limits': const {}, 'pin_hash': pin,
      }),
      PullItem(type: 'user', id: watcherId, data: {
        'code': 9, 'name': 'Gerente Centro', 'is_admin': false, 'roles': const [],
        'permissions': const ['sales.sell', 'products.competitor_prices'], 'limits': const {}, 'pin_hash': pin,
      }),
      PullItem(type: 'product', id: dipirona, data: {...withCost.data!, 'average_cost': 4.1234, 'abc_curve': 'A'}),
      product(soro, 2, 'Soro Fisiológico', '7890000000024', 5, {'id': soro, 'manufacturer_id': 'M2'}),
      const PullItem(type: 'stock', id: dipirona, data: {
        'quantity': 7,
        'batches': [
          {'id': '019a0000-0000-7000-8000-0000000000b1', 'number': 'L-77', 'expires_on': '2027-03-31', 'quantity': 7},
        ],
      }),
      // Promoção do fabricante M1 até o fim do mês; pagamento em PIX e cupom não contam na oferta.
      PullItem(type: 'discount_rule', id: promotionId, data: rule(promotionId, 'Promoção M1', {
        'kind': 'promotion', 'level': 'manufacturer', 'target_id': 'M1', 'percent': 15, 'valid_to': '2026-11-30T15:00:00Z',
      })),
      PullItem(type: 'discount_rule', id: '019b0000-0000-7000-8000-00000000000a', data: rule(
        '019b0000-0000-7000-8000-00000000000a', 'PIX 5%', {'kind': 'payment_method', 'payment_method': 'pix', 'percent': 5})),
      PullItem(type: 'discount_rule', id: '019b0000-0000-7000-8000-00000000000c', data: rule(
        '019b0000-0000-7000-8000-00000000000c', 'Compra acima de R\$ 1', {'kind': 'cart_total', 'min_total': 1, 'percent': 20})),
      PullItem(type: 'discount_rule', id: '019b0000-0000-7000-8000-00000000000b', data: rule(
        '019b0000-0000-7000-8000-00000000000b', 'Cupom VERAO', {'kind': 'coupon', 'coupon': 'VERAO', 'percent': 10})),
    ]),
    now: DateTime.utc(2026, 11, 24, 12),
  );
  return database;
}

void main() {
  late String pin;
  final now = DateTime.utc(2026, 11, 24, 13);

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  PosController controllerFor(
    LocalDatabase database, {
    Future<Map<String, dynamic>> Function(String productId, String operatorId)? competitorPrices,
  }) => PosController(
    database: database,
    auth: PosAuth(database: database, clock: () => now),
    printer: FakePrinter.new,
    terminalNumber: () => 1,
    clock: () => now,
    competitorPrices: competitorPrices,
  );

  test('oferta: o preço de 1 unidade com as promoções de hoje, sem cliente, pagamento nem cupom', () {
    final database = seeded(pin);
    final controller = controllerFor(database);
    final offer = controller.offerFor(database.saleProductById(dipirona)!)!;
    expect(offer.priceCents, 850);
    expect(offer.name, 'Promoção M1');
    expect(offer.until, DateTime.utc(2026, 11, 30, 15));
    // Só PIX, cupom e o valor mínimo da compra valeriam: sem oferta.
    expect(controller.offerFor(database.saleProductById(soro)!), isNull);
    // O custo médio fica na cópia local, em centavos.
    expect(database.productDetails(dipirona)!['average_cost_cents'], 412);
    expect(database.productDetails(soro)!['average_cost_cents'], isNull);
    // Custo novo (outra entrada) chega na próxima página.
    final again = product(soro, 2, 'Soro Fisiológico', '7890000000024', 5, {'id': soro, 'manufacturer_id': 'M2'});
    database.applyPage(PullPage(format: 4, until: '11', items: [PullItem(type: 'product', id: soro, data: {...again.data!, 'average_cost': 2.005})]), now: now);
    expect(database.productDetails(soro)!['average_cost_cents'], 201);
    database.close();
  });

  test('a curva ABC do produto fica na cópia local; sem curva, letra desconhecida ou central antiga ficam vazias', () {
    final database = seeded(pin);
    expect(database.productDetails(dipirona)!['abc_curve'], 'A');
    expect(database.saleProductById(dipirona)!.abcCurve, 'A');
    expect(database.productDetails(soro)!['abc_curve'], isNull);
    expect(database.saleProductById(soro)!.abcCurve, isNull);
    final base = product(soro, 2, 'Soro Fisiológico', '7890000000024', 5, {'id': soro, 'manufacturer_id': 'M2'});
    // Entra na curva D; depois a central manda uma letra que este caixa não conhece; por fim, sai da curva.
    database.applyPage(PullPage(format: 4, until: '11', items: [PullItem(type: 'product', id: soro, data: {...base.data!, 'abc_curve': 'D'})]), now: now);
    expect(database.saleProductById(soro)!.abcCurve, 'D');
    database.applyPage(PullPage(format: 4, until: '12', items: [PullItem(type: 'product', id: soro, data: {...base.data!, 'abc_curve': 'Z'})]), now: now);
    expect(database.saleProductById(soro)!.abcCurve, isNull);
    final first = product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', 10, {'id': dipirona, 'manufacturer_id': 'M1'});
    database.applyPage(PullPage(format: 4, until: '13', items: [PullItem(type: 'product', id: dipirona, data: {...first.data!})]), now: now);
    expect(database.saleProductById(dipirona)!.abcCurve, isNull);
    database.close();
  });

  Future<void> open(WidgetTester tester, LocalDatabase database, PosController controller, String productId) async {
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showProductInfo(context, controller, database.saleProductById(productId)!),
            child: const Text('abrir'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
  }

  String figure(WidgetTester tester, String key) => find
      .descendant(of: find.byKey(Key(key)), matching: find.byType(RichText))
      .evaluate()
      .map((element) => (element.widget as RichText).text.toPlainText())
      .join(' | ');

  testWidgets('cartões e tabelas; o custo só para quem vê compras', (tester) async {
    final database = seeded(pin);
    final controller = controllerFor(database);
    await tester.runAsync(() => controller.login('3', '2468'));
    await open(tester, database, controller, dipirona);
    expect(find.byKey(const Key('product-info')), findsOneWidget);
    expect(figure(tester, 'product-info-price'), allOf(contains('PREÇO'), contains('R\$ 10,00')));
    expect(figure(tester, 'product-info-offer'), allOf(contains('R\$ 8,50'), contains('PROMOÇÃO M1 · ATÉ 30/11/2026')));
    expect(figure(tester, 'product-info-cost'), contains('SEM PERMISSÃO'));
    expect(figure(tester, 'product-info-cost'), isNot(contains('4,12')));
    expect(figure(tester, 'product-info-stock'), contains('7'));
    // As informações de antes, agora em tabela.
    expect(find.descendant(of: find.byKey(const Key('product-info-details')), matching: find.byType(DataTable)), findsOneWidget);
    expect(find.byKey(const Key('info-Fabricante')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('product-info-barcodes')), matching: findText('7890000000017')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('product-info-batches')), matching: findText('L-77')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('product-info-batches')), matching: findText('31/03/2027')), findsOneWidget);
    await tester.tap(find.byKey(const Key('product-info-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('product-info')), findsNothing);

    // Quem vê compras vê o custo médio; o produto sem entrada por nota fica sem custo e sem oferta.
    controller.logout();
    await tester.runAsync(() => controller.login('8', '2468'));
    await open(tester, database, controller, dipirona);
    expect(figure(tester, 'product-info-cost'), contains('R\$ 4,12'));
    await tester.tap(find.byKey(const Key('product-info-close')));
    await tester.pumpAndSettle();
    await open(tester, database, controller, soro);
    expect(figure(tester, 'product-info-cost'), contains('SEM CUSTO'));
    expect(figure(tester, 'product-info-offer'), contains('SEM OFERTA'));
    expect(find.descendant(of: find.byKey(const Key('product-info-batches')), matching: findText('Nenhum lote na cópia local.')), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
    database.close();
  });

  testWidgets('autoatendimento: quem está na tela é o cliente, o custo não aparece', (tester) async {
    final database = seeded(pin, profile: 'self_service');
    final controller = controllerFor(database);
    await tester.runAsync(() => controller.login('8', '2468'));
    await open(tester, database, controller, dipirona);
    expect(figure(tester, 'product-info-cost'), contains('SEM PERMISSÃO'));
    expect(figure(tester, 'product-info-offer'), contains('R\$ 8,50'));
    await tester.binding.setSurfaceSize(null);
    database.close();
  });

  test('cores dos preços: menor azul, seguinte verde, do meio amarelo, maior vermelho; iguais com a mesma cor', () {
    expect(priceTones({'a': 1000, 'b': 900, 'c': 1500, 'd': 1200}),
        {'a': priceToneSecond, 'b': priceToneLowest, 'c': priceToneHighest, 'd': priceToneMiddle});
    expect(priceTones({'a': 1000, 'b': 1000, 'c': 1500, 'd': null}), {'a': priceToneLowest, 'b': priceToneLowest, 'c': priceToneHighest});
    expect(priceTones({'a': 1000, 'b': null}), isEmpty);
    expect(priceTones({'a': 1000, 'b': 1000}), isEmpty);
  });

  group('preços da concorrência (do Catálogo, com internet)', () {
    final asked = <(String, String)>[];
    Object answer = const <String, dynamic>{};
    Future<Map<String, dynamic>> lookup(String productId, String operatorId) async {
      asked.add((productId, operatorId));
      final current = answer;
      if (current is Map<String, dynamic>) return current;
      throw current;
    }

    Finder inTable(String text) => find.descendant(of: find.byKey(const Key('product-info-competitors')), matching: findText(text));

    setUp(() {
      asked.clear();
      answer = {
        'city': 'Curitiba',
        'state': 'PR',
        'items': [
          {
            'product_id': dipirona,
            'all': {'count': 2, 'min': 13.9, 'average': 14.9, 'max': 15.9},
            'city': {'count': 1, 'min': 13.9, 'average': 13.9, 'max': 13.9},
            'prices': [
              {
                'sold_at': '2026-12-04T14:36:00Z', 'store_name': 'Farmácia Perto', 'address': 'Praça Central, 92', 'city': 'CURITIBA',
                'state': 'PR', 'description': 'DIPIRONA 500MG', 'ncm': '30049099', 'doc_number': '00006863', 'distance_km': 0.03, 'list_price': 23.84, 'discount': 9.94, 'price': 13.9, 'same_city': true,
              },
              {
                'sold_at': '2026-12-02T10:00:00Z', 'store_name': 'Farmácia Longe', 'address': '', 'city': 'LONDRINA', 'state': 'PR',
                'description': 'DIPIRONA', 'list_price': null, 'discount': null, 'price': 15.9, 'same_city': false,
              },
            ],
          },
        ],
      };
    });

    testWidgets('com a permissão: a tabela vem do Catálogo, cidade da filial primeiro, com menor, média e maior', (tester) async {
      final database = seeded(pin);
      final controller = controllerFor(database, competitorPrices: lookup);
      await tester.runAsync(() => controller.login('9', '2468'));
      await open(tester, database, controller, dipirona);
      expect(asked, [(dipirona, watcherId)]);
      // Menor, média e maior em cartões, depois a tabela.
      expect(figure(tester, 'product-info-competitor-min'), allOf(contains('R\$ 13,90'), contains('2 VENDAS')));
      expect(figure(tester, 'product-info-competitor-average'), contains('R\$ 14,90'));
      expect(figure(tester, 'product-info-competitor-max'), contains('R\$ 15,90'));
      expect(tester.getTopLeft(find.byKey(const Key('product-info-competitors'))).dy,
          lessThan(tester.getTopLeft(find.byKey(const Key('product-info-details'))).dy));
      // Bordas: oferta 8,50 (menor) azul, preço 10,00 verde, 13,90 e 14,90 amarelas, 15,90 (maior) vermelha; custo sem cor.
      Color? accent(String key) => tester.widget<PdvFigure>(find.byKey(Key(key))).accent;
      expect([
        for (final key in ['offer', 'price', 'competitor-min', 'competitor-average', 'competitor-max', 'cost']) accent('product-info-$key'),
      ], [priceToneLowest, priceToneSecond, priceToneMiddle, priceToneMiddle, priceToneHighest, null]);
      expect(inTable('Farmácia Perto'), findsOneWidget);
      expect(inTable('Praça Central, 92 · CURITIBA/PR'), findsOneWidget);
      expect(inTable('R\$ 23,84'), findsOneWidget);
      expect(inTable('R\$ 9,94'), findsOneWidget);
      expect(inTable('30049099'), findsOneWidget);
      expect(inTable('00006863'), findsOneWidget);
      expect(inTable('0,03 km'), findsOneWidget);
      expect(inTable('LONDRINA/PR'), findsOneWidget);
      // A cidade da filial vem primeiro, como a central mandou.
      expect(tester.getTopLeft(inTable('Farmácia Perto')).dy, lessThan(tester.getTopLeft(inTable('Farmácia Longe')).dy));
      await tester.binding.setSurfaceSize(null);
      database.close();
    });

    testWidgets('sem internet ou sem nada no Catálogo: a mensagem fica na tabela; o resto da tela continua', (tester) async {
      final database = seeded(pin);
      final controller = controllerFor(database, competitorPrices: lookup);
      await tester.runAsync(() => controller.login('9', '2468'));
      answer = const ApiException('FA001');
      await open(tester, database, controller, dipirona);
      expect(find.descendant(of: find.byKey(const Key('product-info-competitors')), matching: findTextContaining('A consulta precisa de internet.')), findsOneWidget);
      expect(figure(tester, 'product-info-price'), contains('R\$ 10,00'));
      await tester.tap(find.byKey(const Key('product-info-close')));
      await tester.pumpAndSettle();
      answer = {'city': 'Curitiba', 'state': 'PR', 'items': [{'product_id': soro, 'all': null, 'city': null, 'prices': []}]};
      await open(tester, database, controller, soro);
      expect(inTable('Nenhum preço da concorrência no Catálogo para este produto.'), findsOneWidget);
      await tester.binding.setSurfaceSize(null);
      database.close();
    });

    testWidgets('sem a permissão ou no autoatendimento: não consulta nem mostra', (tester) async {
      final database = seeded(pin);
      final controller = controllerFor(database, competitorPrices: lookup);
      await tester.runAsync(() => controller.login('8', '2468'));
      await open(tester, database, controller, dipirona);
      expect(find.byKey(const Key('product-info-competitors')), findsNothing);
      await tester.tap(find.byKey(const Key('product-info-close')));
      await tester.pumpAndSettle();
      final self = seeded(pin, profile: 'self_service');
      final selfController = controllerFor(self, competitorPrices: lookup);
      await tester.runAsync(() => selfController.login('9', '2468'));
      await open(tester, self, selfController, dipirona);
      expect(find.byKey(const Key('product-info-competitors')), findsNothing);
      expect(asked, isEmpty);
      await tester.binding.setSurfaceSize(null);
      database.close();
      self.close();
    });
  });
}
