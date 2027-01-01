// Desconto DVA no caixa: a conta, a reserva na central, a venda, a saída da venda e a janela.
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/sale_dva.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'caps_finders.dart';
import 'menu_helper.dart';
import 'pos_test.dart' show FakePrinter, hashFor;
import 'sale_coupon_test.dart' as coupons show branchId, coupon, dipirona, operatorId, shampoo, synced;

const shampoo = coupons.shampoo;
const dipirona = coupons.dipirona;
const rival = (id: 'c1', name: 'REDE DO CENTRO');
late String pin;

LocalDatabase seeded({String profile = 'cashier', bool allowed = true}) {
  final database = LocalDatabase.inMemory();
  PullItem product(String id, int number, String name) => PullItem(type: 'product', id: id, data: {
    'code': number, 'name': name, 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': false,
    'barcodes': [
      {'id': '019a0000-0000-7001-8000-0000000000${20 + number}', 'code': '789000000000$number', 'is_primary': true, 'fraction_quantity': null},
    ],
    'taxes': const [], 'discount_subject': {'id': id, 'department_id': '019a0000-0000-7000-8000-0000000000d1'},
  });
  database.applyPage(
    PullPage(format: 6, until: '10', items: [
      PullItem(type: 'fiscal', id: coupons.branchId, data: {
        'branch': {'id': coupons.branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [], 'last_sale_number': null, 'fixed_seller_id': coupons.operatorId, 'terminal_profile': profile,
      }),
      PullItem(type: 'user', id: coupons.operatorId, data: {
        'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [],
        'permissions': [
          'sales.sell', 'sales.quote', 'pdv.sale_cancel', 'pdv.sale_item_reduce', 'pdv.sale_item_remove', if (allowed) 'sales.dva_discount',
        ],
        'limits': const {'cash_withdrawal': 1000, 'sale_discount': 50}, 'pin_hash': pin,
      }),
      product(shampoo, 1, 'Shampoo'),
      product(dipirona, 2, 'Dipirona 500 mg'),
      const PullItem(type: 'stock', id: shampoo, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
    ]),
    now: coupons.synced,
  );
  return database;
}

void main() {
  late FakeApi api;
  late LocalDatabase database;
  late PosController controller;
  final now = coupons.synced.add(const Duration(minutes: 5));

  PosController build() => PosController(
    database: database,
    auth: PosAuth(database: database, clock: () => now),
    printer: FakePrinter.new,
    terminalNumber: () => 1,
    couponReserve: (code, customerId) => api.couponReserve(accessToken: 't', code: code, customerId: customerId),
    couponRelease: (id) => api.couponRelease(accessToken: 't', reservationId: id),
    dvaOptions: (userId, saleRef) => api.dvaOptions(accessToken: 't', userId: userId, saleRef: saleRef),
    dvaReserve: (data) => api.dvaReserve(accessToken: 't', data: data),
    dvaRelease: (ids) => api.dvaRelease(accessToken: 't', reservationIds: ids),
    clock: () => now,
  );

  Future<void> open({String profile = 'cashier', bool allowed = true}) async {
    database.close();
    database = seeded(profile: profile, allowed: allowed);
    controller = build();
    await controller.login('3', '2468');
    controller.openShift(10000);
  }

  setUpAll(() async => pin = await hashFor('2468'));
  setUp(() {
    api = FakeApi();
    database = seeded();
  });
  tearDown(() => database.close());

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
  CartLine lineOf(String id) => controller.cart.lines.firstWhere((line) => line.product.id == id);

  /// Três shampoos e uma dipirona, a R$ 10 cada.
  void sell() {
    controller.scan('7890000000001');
    controller.setQuantity(lineOf(shampoo), 3000);
    controller.scan('7890000000002');
  }

  Future<bool> dva(String? productId, int price, int amount) =>
      controller.applyDva(productId: productId, competitor: rival, competitorPriceCents: price, amountCents: amount);
  List<Map<String, dynamic>> itemsOf(Map<String, Object?> sale) => (sale['items']! as List).cast<Map<String, dynamic>>();
  Map<String, Object?> lastSale() => database.nextOutboxBatch().lastWhere((item) => item.kind == 'sale').payload;
  Future<void> pay() async {
    controller.startPayment();
    controller.skipInvoiceDocument();
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.remainingCents));
    await controller.finish();
    expect(controller.notice, isNull);
  }

  group('conta', () {
    SaleDva of({int price = 800, int reserved = 600, String? product = 'p'}) =>
        SaleDva(reservationId: 'r', competitorName: 'X', competitorPriceCents: price, reservedCents: reserved, productId: product);

    test('vai até o preço do concorrente e nunca passa do reservado', () {
      expect(of().shares([3000], 3000), [600]);
      expect(of().shares([2500], 3000), [100]);
      expect(of().shares([2400], 3000), [0]);
      expect(of().shares([4000], 4000), [600]);
      // O produto em dois itens (lotes) divide na proporção.
      expect(of().shares([2000, 1000], 3000), [400, 200]);
      expect(of(product: null, price: 2000, reserved: 9999).shares([1000, 0, 2000], 0), [333, 0, 667]);
    });
  });

  group('caixa', () {
    test('no produto: desconta depois dos outros, sem virar desconto manual, e a venda confirma', () async {
      await open();
      sell();
      controller.applyDiscount(lineOf(shampoo), 300);
      expect(controller.cart.dvaBaseCents(shampoo), 2700);
      expect(await dva(shampoo, 800, 300), isTrue);
      expect(api.dvaReserves.single, {
        'userId': coupons.operatorId, 'saleRef': controller.cart.dvaRef, 'competitorId': 'c1', 'scope': 'item', 'productId': shampoo,
        'quantity': 3.0, 'ourTotal': 27.0, 'competitorPrice': 8.0, 'amount': 3.0, 'replaces': null,
      });
      expect([lineOf(shampoo).manualDiscountCents, lineOf(shampoo).dvaDiscountCents, controller.cart.totalCents], [300, 300, 3400]);
      expect(lineOf(shampoo).warnings, contains('DVA: -R\$ 3,00'));
      expect(controller.info, 'DVA de R\$ 3,00 lançado. Verba da loja no mês: R\$ 97,00.');
      expect(controller.remainingIfPaidWith(PaymentMethod.pix), 3400);
      await pay();
      final sale = lastSale();
      expect(sale['dva_uses'], [{'reservation_id': 'dva-1', 'amount': 3.0, 'product_id': shampoo}]);
      expect([itemsOf(sale).first['discount'], itemsOf(sale).first['dva_discount'], itemsOf(sale).first['total']], [6, 3, 24]);
      expect(itemsOf(sale).last.containsKey('dva_discount'), isFalse);
      expect([sale['discount_total'], sale['total']], [6, 34]);
      // Usada: não volta para a loja. A venda seguinte começa limpa.
      expect([api.dvaReleased, controller.cart.dvas], [isEmpty, isEmpty]);
    });

    test('na nota toda, junto com o do produto: cada um com a sua parte', () async {
      await open();
      sell();
      await dva(shampoo, 800, 600);
      expect(controller.cart.dvaBaseCents(null), 3400);
      expect(await dva(null, 3000, 400), isTrue);
      expect(api.dvaReserves.last, containsPair('ourTotal', 34.0));
      expect(api.dvaReserves.last, containsPair('productId', null));
      expect(controller.cart.totalCents, 3000);
      await pay();
      final sale = lastSale();
      expect(sale['dva_uses'], [
        {'reservation_id': 'dva-1', 'amount': 6.0, 'product_id': shampoo},
        {'reservation_id': 'dva-2', 'amount': 4.0, 'product_id': null},
      ]);
      expect([for (final item in itemsOf(sale)) item['dva_discount']], [8.82, 1.18]);
    });

    test('com cupom: o cupom não perde a base, e o DVA encolhe para não passar do concorrente', () async {
      api.coupons['ANA10'] = coupons.coupon(kind: 'percent', value: 10, min: 0, departments: const []);
      await open();
      sell();
      await dva(shampoo, 800, 600);
      expect(await controller.useCoupon('ANA10'), isTrue);
      expect([lineOf(shampoo).couponDiscountCents, lineOf(shampoo).dvaDiscountCents, lineOf(shampoo).totalCents], [300, 300, 2400]);
    });

    test('mudou a quantidade: o do produto acompanha e o da nota sai; lançar de novo troca', () async {
      await open();
      sell();
      await dva(shampoo, 800, 600);
      await dva(null, 3000, 400);
      controller.setQuantity(lineOf(shampoo), 2000);
      expect([lineOf(shampoo).dvaDiscountCents, controller.cart.totalCents], [400, 2600]);
      expect(api.dvaReleased, ['dva-2']);
      await dva(shampoo, 700, 600);
      expect(api.dvaReserves.last, containsPair('replaces', 'dva-1'));
      expect([controller.cart.dvas.length, lineOf(shampoo).totalCents, api.dvaReleased], [1, 1400, ['dva-2']]);
    });

    test('tirar o DVA, excluir o produto e cancelar a venda devolvem a verba', () async {
      await open();
      sell();
      await dva(shampoo, 800, 600);
      controller.removeDva(shampoo);
      expect([controller.cart.discountCents, api.dvaReleased], [0, ['dva-1']]);
      await dva(dipirona, 800, 200);
      controller.remove(lineOf(dipirona));
      expect([controller.cart.dvas, api.dvaReleased.last], [isEmpty, 'dva-2']);
      await dva(shampoo, 800, 600);
      expect(await controller.discardCart(), isTrue);
      expect(api.dvaReleased.last, 'dva-3');
    });

    test('desconto dado depois zera o DVA: a venda segue e a verba volta', () async {
      await open();
      sell();
      await dva(shampoo, 800, 600);
      controller.applyDiscount(lineOf(shampoo), 700);
      expect(controller.cart.dvaDiscountCents, 0);
      await pay();
      expect(lastSale().containsKey('dva_uses'), isFalse);
      expect(api.dvaReleased, ['dva-1']);
    });

    test('fechar o caixa no meio da venda não perde o DVA', () async {
      await open();
      sell();
      await dva(shampoo, 800, 600);
      final ref = controller.cart.dvaRef;
      final again = build();
      expect([again.cart.dvas.single.reservationId, again.cart.dvaRef, again.cart.totalCents], ['dva-1', ref, 3400]);
    });

    test('sem internet e sem a permissão, não lança; orçamento e autoatendimento não têm o botão', () async {
      await open();
      sell();
      api.dvaFailure = const ApiException('FA001');
      expect([await controller.loadDva(), noticeCode()], [null, 'FA465']);
      expect([await dva(shampoo, 800, 600), noticeCode(), controller.cart.totalCents, controller.busy], [false, 'FA465', 4000, false]);
      for (final (profile, allowed) in [('cashier', false), ('quote', true), ('self_service', true)]) {
        await open(profile: profile, allowed: allowed);
        expect(controller.canDva, isFalse, reason: profile);
      }
    });
  });

  group('janela', () {
    Future<void> show(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1366, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(open);
      sell();
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await openMenu(tester);
      await tester.tap(find.byKey(const Key('menu-dva')));
      await tester.pumpAndSettle();
    }
    String amount(WidgetTester tester) => tester.widget<EditableText>(
      find.descendant(of: find.byKey(const Key('dva-amount')), matching: find.byType(EditableText)),
    ).controller.text;
    Future<void> type(WidgetTester tester, String key, String text) async {
      await tester.enterText(find.byKey(Key(key)), text);
      await tester.pumpAndSettle();
    }

    testWidgets('um item: pede o produto, calcula a diferença e lança', (tester) async {
      api.dvaMax = 5;
      await show(tester);
      expect(findText('Verba da loja no mês: R\$ 100,00. Máximo por venda: R\$ 5,00'), findsOneWidget);
      await tester.tap(find.byKey(const Key('dva-confirm')));
      await tester.pumpAndSettle();
      expect(findText('⚠ Escolha o produto.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('dva-product')));
      await tester.pumpAndSettle();
      await tester.tap(findText('Shampoo').last);
      await tester.pumpAndSettle();
      expect(findText('Nosso preço, já com os descontos: R\$ 30,00 (quantidade 3)'), findsOneWidget);
      await type(tester, 'dva-price', '8');
      // A diferença é R$ 6, mas o máximo por venda só cobre R$ 5.
      expect(findText('Diferença: R\$ 6,00'), findsOneWidget);
      expect(amount(tester), '5,00');
      await type(tester, 'dva-amount', '6');
      await tester.tap(find.byKey(const Key('dva-confirm')));
      await tester.pumpAndSettle();
      expect(findText('⚠ A verba só cobre R\$ 5,00 nesta venda.'), findsOneWidget);
      await type(tester, 'dva-amount', '4,50');
      await tester.tap(find.byKey(const Key('dva-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('dva-confirm')), findsNothing);
      expect(controller.cart.totalCents, 3550);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a nota toda: o concorrente mais caro não gera DVA; dá para tirar depois', (tester) async {
      await show(tester);
      await tester.tap(findText('A nota toda'));
      await tester.pumpAndSettle();
      await type(tester, 'dva-price', '40');
      await tester.tap(find.byKey(const Key('dva-confirm')));
      await tester.pumpAndSettle();
      expect(findText('⚠ O concorrente não está mais barato que o nosso preço.'), findsOneWidget);
      await type(tester, 'dva-price', '35');
      expect(amount(tester), '5,00');
      await tester.tap(find.byKey(const Key('dva-confirm')));
      await tester.pumpAndSettle();
      expect(controller.cart.totalCents, 3500);
      await openMenu(tester);
      await tester.tap(find.byKey(const Key('menu-dva')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('dva-remove-sale')));
      await tester.pumpAndSettle();
      expect([controller.cart.totalCents, api.dvaReleased], [4000, ['dva-1']]);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('sem concorrente cadastrado, diz onde cadastrar', (tester) async {
      api.dvaCompetitors = [];
      await show(tester);
      expect(find.byKey(const Key('dva-none')), findsOneWidget);
      expect(find.byKey(const Key('dva-confirm')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
