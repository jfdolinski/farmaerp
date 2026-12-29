// Cupom de desconto no caixa: rateio nos itens, reserva na central, venda, cupom ganho e o papel.
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/sale_coupon.dart';
import 'package:farmaerp_pdv/pos/scan_code.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'caps_finders.dart';
import 'pos_test.dart' show FakePrinter, hashFor;

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const shampoo = '019a0000-0000-7000-8000-000000000027';
const dipirona = '019a0000-0000-7000-8000-000000000028';
const hygiene = '019a0000-0000-7000-8000-0000000000d1';
const medicine = '019a0000-0000-7000-8000-0000000000d2';
const customerId = '019a0000-0000-7000-8000-000000000032';
const otherCustomer = '019a0000-0000-7000-8000-000000000033';
const code = 'K0123456789';

final synced = DateTime.utc(2026, 12, 29, 13);
late String pin;

Map<String, dynamic> coupon({String kind = 'amount', num value = 15, num min = 60, bool once = false, List<String> departments = const [hygiene]}) => {
  'name': 'VOLTE SEMPRE', 'discount_kind': kind, 'discount_value': value, 'min_total': min, 'once_per_customer': once,
  'departments': [for (final id in departments) {'id': id, 'name': 'HIGIENE'}],
};

LocalDatabase seeded({String profile = 'cashier', bool award = true}) {
  final database = LocalDatabase.inMemory();
  PullItem product(String id, int number, String name, String department) => PullItem(type: 'product', id: id, data: {
    'code': number, 'name': name, 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': false,
    'barcodes': [
      {'id': '019a0000-0000-7001-8000-0000000000${20 + number}', 'code': '789000000000$number', 'is_primary': true, 'fraction_quantity': null},
    ],
    'taxes': const [], 'discount_subject': {'id': id, 'department_id': department},
  });
  database.applyPage(
    PullPage(format: 6, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [], 'last_sale_number': null, 'fixed_seller_id': operatorId, 'coupon_award': award,
        'terminal_profile': profile,
      }),
      PullItem(type: 'user', id: operatorId, data: {
        'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [],
        'permissions': const ['sales.sell', 'sales.quote', 'pdv.sale_cancel', 'pdv.quote_clear', 'pdv.sale_item_reduce'],
        'limits': const {'cash_withdrawal': 1000, 'sale_discount': 50}, 'pin_hash': pin,
      }),
      product(shampoo, 1, 'Shampoo', hygiene),
      product(dipirona, 2, 'Dipirona 500 mg', medicine),
      const PullItem(type: 'stock', id: shampoo, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
    ]),
    now: synced,
  );
  return database;
}

const cashForm = '019c0000-0000-7000-8000-000000000001';

/// A forma Dinheiro do cadastro, com a impressão do comprovante escolhida.
void receiptPrint(LocalDatabase database, String mode) => database.applyPage(
  PullPage(format: 6, until: '11', items: [
    PullItem(type: 'payment_form', id: cashForm, data: {
      'name': 'Dinheiro', 'kind': 'cash', 'card_brand': null, 'asks_authorization': false, 'position': 1, 'receipt_print': mode,
    }),
  ]),
  now: synced,
);

void main() {
  group('rateio', () {
    SaleCoupon of(Map<String, dynamic> json) => SaleCoupon.fromJson({...json, 'code': code, 'reservation_id': 'r'});

    test('a soma fecha no centavo e a parte nunca passa do item', () {
      expect(of(coupon(value: 10, min: 11)).shares([1000, 1000, 1000]), [333, 334, 333]);
      expect(of(coupon()).shares([6000, 0]), [1500, 0]);
      expect(of(coupon()).shares([5999]), [0]);
      expect(of(coupon()).shares(const []), isEmpty);
      final shares = of(coupon(value: 59.99, min: 60)).shares([1, 5998, 1]);
      expect(shares.fold(0, (a, b) => a + b), 5999);
      expect([for (final (i, cents) in [1, 5998, 1].indexed) shares[i] <= cents], everyElement(isTrue));
    });

    test('percentual: meio centavo sobe, como na central, e a venda não zera', () {
      expect(of(coupon(kind: 'percent', value: 10, min: 0)).shares([1005]), [101]);
      expect(of(coupon(kind: 'percent', value: 7.5, min: 0)).shares([1000]), [75]);
      expect(of(coupon(kind: 'percent', value: 99.99, min: 0)).shares([2]), [1]);
      expect(of(coupon(kind: 'percent', value: 50, min: 0)).shares([1]), [0]);
    });
  });

  test('o código do cupom é reconhecido no campo da venda', () {
    expect((parseScanCode('k0123456789')! as CouponScan).code, code);
    expect(parseScanCode('K012345678'), isNull);
    expect(looksLikeScanCode('K0123'), isTrue);
    expect(looksLikeScanCode('KIT'), isFalse);
  });

  group('caixa', () {
    late FakeApi api;
    late LocalDatabase database;
    late FakePrinter printer;
    late PosController controller;
    final now = synced.add(const Duration(minutes: 5));

    PosController build() => PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      couponReserve: (code, customerId) => api.couponReserve(accessToken: 't', code: code, customerId: customerId),
      couponRelease: (id) => api.couponRelease(accessToken: 't', reservationId: id),
      couponAward: (saleId, customerId, items) => api.couponAward(accessToken: 't', saleId: saleId, customerId: customerId, items: items),
      clock: () => now,
    );

    setUpAll(() async => pin = await hashFor('2468'));
    setUp(() async {
      api = FakeApi()..coupons[code] = coupon();
      database = seeded();
      printer = FakePrinter();
      controller = build();
      await controller.login('3', '2468');
      controller.openShift(10000);
    });
    tearDown(() => database.close());

    String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
    CartLine lineOf(String id) => controller.cart.lines.firstWhere((line) => line.product.id == id);
    void sell({int shampoos = 7, int others = 1}) {
      controller.scan('7890000000001');
      controller.setQuantity(lineOf(shampoo), shampoos * 1000);
      if (others == 0) return;
      controller.scan('7890000000002');
      controller.setQuantity(lineOf(dipirona), others * 1000);
    }
    void identify(String id) {
      controller.cart.customer = SaleCustomer(id: id, name: 'Cliente Demonstração', code: 1);
      controller.reprice();
      controller.notifyListeners();
    }
    Future<void> pay({String? form}) async {
      controller.startPayment();
      controller.skipInvoiceDocument();
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.remainingCents, formId: form));
      await controller.finish();
    }
    List<Map<String, Object?>> sales() =>
        database.nextOutboxBatch().where((item) => item.kind == 'sale').map((item) => item.payload).toList();

    test('desconta do valor final, só no departamento participante, e a venda leva a reserva', () async {
      sell();
      controller.scan('k0123456789');
      await Future<void>.delayed(Duration.zero);
      expect(controller.notice, isNull);
      expect([lineOf(shampoo).couponDiscountCents, lineOf(dipirona).couponDiscountCents, controller.cart.totalCents], [1500, 0, 6500]);
      expect(lineOf(shampoo).warnings, contains('Cupom: -R\$ 15,00'));
      // Desconto do caixa por cima: o cupom conta depois dele e não vira desconto manual.
      controller.applyDiscount(lineOf(shampoo), 700);
      expect([lineOf(shampoo).manualDiscountCents, lineOf(shampoo).discountCents, controller.cart.totalCents], [700, 2200, 5800]);
      expect(controller.remainingIfPaidWith(PaymentMethod.pix), 5800);
      await pay();
      expect(controller.notice, isNull);
      final sale = sales().single;
      expect(sale['coupon_use'], {'reservation_id': 'reserva-1'});
      expect(sale['coupon'], isNull);
      final items = (sale['items'] as List).cast<Map<String, dynamic>>();
      expect([items.first['discount'], items.first['coupon_discount'], items.first['total']], [22, 15, 48]);
      expect(items.last.containsKey('coupon_discount'), isFalse);
      expect([sale['subtotal'], sale['discount_total'], sale['total']], [80, 22, 58]);
      expect(api.couponReleased, isEmpty);
      // A venda seguinte começa sem o cupom.
      expect(controller.cart.saleCoupon, isNull);
    });

    test('abaixo da compra mínima avisa e entra sozinho; vendida sem chegar, o cupom fica livre', () async {
      sell(shampoos: 5);
      expect(await controller.useCoupon(code), isTrue);
      expect([noticeCode(), controller.cart.discountCents], ['FA456', 0]);
      controller.setQuantity(lineOf(shampoo), 6000);
      expect(controller.cart.discountCents, 1500);
      controller.setQuantity(lineOf(shampoo), 5000);
      expect(controller.cart.discountCents, 0);
      await pay();
      expect(sales().single.containsKey('coupon_use'), isFalse);
      expect(api.couponReleased, ['reserva-1']);
    });

    test('tirar o cupom, trocar por outro e cancelar a venda soltam a reserva', () async {
      sell();
      await controller.useCoupon(code);
      controller.removeCoupon();
      expect([controller.cart.discountCents, api.couponReleased], [0, ['reserva-1']]);
      api.coupons['ANA10'] = coupon(kind: 'percent', value: 10, min: 0, departments: const []);
      await controller.useCoupon(code);
      await controller.useCoupon('ana10');
      expect([controller.cart.discountCents, api.couponReleased.last], [800, 'reserva-2']);
      expect(await controller.discardCart(), isTrue);
      expect(api.couponReleased.last, 'reserva-3');
    });

    test('um uso por cliente: pede o cliente e sai da venda se ele mudar', () async {
      api.coupons['ANA10'] = coupon(kind: 'percent', value: 10, min: 0, once: true);
      sell();
      expect(await controller.useCoupon('ANA10'), isFalse);
      expect(noticeCode(), 'FA452');
      identify(customerId);
      expect(await controller.useCoupon('ANA10'), isTrue);
      expect(api.couponCustomers, [customerId]);
      expect(controller.cart.discountCents, 700);
      identify(otherCustomer);
      expect([controller.cart.saleCoupon, controller.cart.discountCents, api.couponReleased], [null, 0, ['reserva-1']]);
    });

    test('sem internet, desconhecido e sem produtos: a venda segue sem o cupom', () async {
      await controller.useCoupon(code);
      expect([controller.info, api.couponCustomers], ['Lance os produtos antes de ler o cupom.', isEmpty]);
      sell();
      api.couponFailure = const ApiException('FA001');
      expect(await controller.useCoupon(code), isFalse);
      expect(noticeCode(), 'FA454');
      api.couponFailure = null;
      expect(await controller.useCoupon('NADA'), isFalse);
      expect([noticeCode(), controller.cart.totalCents, controller.busy], ['FA832', 8000, false]);
    });

    test('fechar o caixa no meio da venda não perde o cupom', () async {
      sell();
      await controller.useCoupon(code);
      final again = build();
      expect([again.cart.saleCoupon?.reservationId, again.cart.couponDiscountCents, again.cart.totalCents], ['reserva-1', 1500, 6500]);
    });

    test('orçamento não prende o cupom', () async {
      database.close();
      database = seeded(profile: 'quote');
      controller = build();
      controller.scan('7890000000001');
      expect(await controller.useCoupon(code), isFalse);
      expect([controller.info, api.couponCustomers], ['O cupom é usado no caixa, ao fechar a venda.', isEmpty]);
    });

    test('cupom ganho: pergunta com o cliente e imprime um papel à parte', () async {
      api.earnedCoupons = [{...coupon(), 'code': code, 'expires_on': '2027-01-28'}];
      sell();
      identify(customerId);
      await pay();
      final ask = api.awardAsks.single;
      expect([ask.saleId, ask.customerId], [sales().single['id'], customerId]);
      expect(ask.items, [{'productId': shampoo, 'total': 70}, {'productId': dipirona, 'total': 10}]);
      final paper = printer.printed['${controller.lastSale!.code}-cupom1']!;
      final name = paper.singleWhere((line) => line.text.trim() == 'VOLTE SEMPRE');
      expect([name.inverse, name.large, name.bold, name.text.length], [true, true, true, receiptLargeWidth]);
      expect(paper.singleWhere((line) => line.barcode).text, code);
      final texts = receiptTexts(paper);
      expect(texts, containsAll(['R\$ 15,00', 'Válido até 28/01/2027', 'Em compras a partir de R\$ 60,00', 'HIGIENE']));
      expect(texts.join(), isNot(contains('Cliente Demonstração')));
      expect(controller.info, endsWith('concluída. O cliente ganhou o cupom VOLTE SEMPRE: entregue o papel.'));
    });

    test('a venda já saiu da tela e do que fica guardado enquanto o caixa espera a central', () async {
      sell();
      identify(customerId);
      controller.startPayment();
      controller.skipInvoiceDocument();
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.remainingCents));
      Object? saved = 'não perguntou';
      api.onAward = () => saved = database.openCart;
      await controller.finish();
      expect([saved, sales().length], [null, 1]);
    });

    test('sem imprimir o comprovante, o papel do cupom sai assim mesmo, e uma vez só', () async {
      api.earnedCoupons = [{...coupon(), 'code': code, 'expires_on': '2027-01-28'}];
      for (final mode in ['none', 'ask']) {
        receiptPrint(database, mode);
        sell();
        identify(customerId);
        await pay(form: cashForm);
        final name = '${controller.lastSale!.code}-cupom1';
        expect(printer.printed.containsKey(name), isTrue, reason: mode);
        expect(printer.printed.containsKey(controller.lastSale!.code), isFalse, reason: mode);
        if (mode != 'ask') continue;
        printer.printed.remove(name);
        await controller.answerReceiptPrint(true);
        expect([printer.printed.containsKey(controller.lastSale!.code), printer.printed.containsKey(name)], [true, false]);
      }
    });

    test('cupom antigo (regra de desconto) continua valendo no mesmo campo, sem internet', () async {
      database.applyPage(
        PullPage(format: 6, until: '11', items: const [
          PullItem(type: 'discount_rule', id: '019b0000-0000-7000-8000-000000000001', data: {
            'id': '019b0000-0000-7000-8000-000000000001', 'name': 'Verão', 'kind': 'coupon', 'coupon': 'VERAO10', 'level': 'store_default',
            'percent': 10, 'stacking': 'cumulative', 'starts_at': null, 'ends_at': null,
          }),
        ]),
        now: synced,
      );
      sell();
      await controller.useCoupon(code);
      expect(controller.cart.couponDiscountCents, 1500);
      expect(await controller.useCoupon('verao10'), isTrue);
      // Um por venda: o da central sai.
      expect([controller.cart.saleCoupon, controller.cart.coupon, controller.cart.discountCents], [null, 'VERAO10', 800]);
      expect(api.couponReleased, ['reserva-1']);
      controller.removeCoupon();
      expect(controller.cart.discountCents, 0);
    });

    test('sem cliente não pergunta; sem internet a venda conclui e a reimpressão pergunta de novo', () async {
      api.earnedCoupons = [{...coupon(kind: 'percent', value: 7.5), 'code': code, 'expires_on': '2027-01-28'}];
      sell();
      await pay();
      expect(api.awardAsks, isEmpty);
      sell();
      identify(customerId);
      api.couponFailure = const ApiException('FA001');
      await pay();
      final name = '${controller.lastSale!.code}-cupom1';
      expect([sales().length, controller.notice, printer.printed.containsKey(name)], [2, null, false]);
      api.couponFailure = null;
      await controller.reprint();
      expect(receiptTexts(printer.printed[name]!), contains('7,5%'));
      expect(api.awardAsks, hasLength(1));
    });

    test('loja sem cupom por compras não pergunta', () async {
      database.close();
      database = seeded(award: false);
      controller = build();
      await controller.login('3', '2468');
      controller.openShift(10000);
      sell();
      identify(customerId);
      await pay();
      expect([sales().length, api.awardAsks], [1, isEmpty]);
    });

    testWidgets('tela do pagamento: aplica, mostra o valor, refaz o que falta e tira', (tester) async {
      sell();
      controller.startPayment();
      controller.skipInvoiceDocument();
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.enterText(find.byKey(const Key('coupon')), code);
      await tester.ensureVisible(find.byKey(const Key('apply-coupon')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('apply-coupon')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      expect(findText(r'Cupom VOLTE SEMPRE: -R$ 15,00'), findsOneWidget);
      String amount() =>
          tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('payment-amount')), matching: find.byType(EditableText))).controller.text;
      expect(amount(), '65,00');
      await tester.ensureVisible(find.byKey(const Key('coupon-remove')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('coupon-remove')));
      await tester.pump();
      expect([find.byKey(const Key('coupon-used')).evaluate().length, amount()], [0, '80,00']);
      await tester.binding.setSurfaceSize(null);
    });
  });

  test('papel nas duas larguras: nada passa da linha', () {
    for (final width in receiptWidthChoices) {
      setReceiptWidth(width);
      final paper = buildCouponReceipt(
        coupon: EarnedCoupon.fromJson({...coupon(), 'name': 'NOME COM 19 LETRAS!', 'code': code, 'expires_on': '2027-01-28'}),
        fiscal: const {'branch': {'name': 'Loja Centro'}}, saleCode: '1-000001', soldAt: synced,
      );
      expect(paper.map((line) => line.text.trim()), contains('NOME COM 19 LETRAS!'), reason: '$width');
      for (final line in paper.where((line) => !line.barcode)) {
        expect(line.text.length, lessThanOrEqualTo(line.large ? receiptLargeWidth : line.small ? receiptSmallWidth : receiptWidth), reason: line.text);
      }
    }
    setReceiptWidth(48);
  });
}
