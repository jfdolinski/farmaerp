import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:farmaerp_pdv/ui/caps.dart' show caps;
import 'package:farmaerp_pdv/ui/caps.dart' as caps_ui show Text;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';

import 'app_test.dart' show FakeApi;
import 'pos_test.dart' show FakePrinter, hashFor;

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const clerkId = '019a0000-0000-7000-8000-0000000000c1';
const supervisorId = '019a0000-0000-7000-8000-00000000000d';
const dipirona = '019a0000-0000-7000-8000-000000000027';
const soro = '019a0000-0000-7000-8000-000000000061';
const clonazepam = '019a0000-0000-7000-8000-000000000033';
const diazepam = '019a0000-0000-7000-8000-000000000034';
const customerId = '019a0000-0000-7000-8000-000000000032';
const deliveryFee = '019a0000-0000-7000-8000-0000000000e1';
const quoteId = '019a0000-0000-7000-8000-0000000000f9';

final synced = DateTime(2026, 11, 24, 10);
late String pin;

PullItem user(String id, int code, String name, List<String> permissions, Map<String, Object?> limits) =>
    PullItem(type: 'user', id: id, data: {
      'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': permissions, 'limits': limits, 'pin_hash': pin,
    });

PullItem product(String id, int code, String name, String barcode, num? price, {String? controlledClass, num? maxDiscount = 20}) => PullItem(
  type: 'product',
  id: id,
  data: {
    'code': code, 'name': name, 'status': 'active', 'price': price, 'fraction_quantity': 1, 'batch_required': false,
    'controlled_class': controlledClass, 'max_discount': maxDiscount,
    'barcodes': [
      {'id': id.replaceFirst('7000', '7001'), 'code': barcode, 'is_primary': true, 'fraction_quantity': null},
    ],
    'taxes': const [],
  },
);

LocalDatabase seeded({String profile = 'cashier'}) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 3, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'terminal_profile': profile,
        'delivery_fee_product_id': deliveryFee,
      }),
      user(operatorId, 3, 'Operador Centro', const ['sales.sell', 'pdv.sale_item_remove', 'pdv.sale_item_reduce', 'sales.quote'], const {'sale_discount': 5}),
      user(clerkId, 6, 'Balconista Ana', const ['sales.quote'], const {'sale_discount': 5}),
      user(supervisorId, 2, 'Gerente Centro', const ['sales.sell', 'sales.zero_stock_release'], const {'sale_discount': 15}),
      product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', 10),
      product(soro, 2, 'Soro Fisiológico', '7890000000024', 5),
      // Sem preço no cadastro, como na loja: vale o valor combinado da entrega.
      product(deliveryFee, 99, 'Taxa de entrega', '2000000000992', null),
      product(clonazepam, 4, 'Clonazepam 2 mg', '7890000000055', 24.5, controlledClass: 'B1'),
      product(diazepam, 5, 'Diazepam 10 mg', '7890000000062', 18, controlledClass: 'B1'),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 10, 'batches': []}),
    ]),
    now: synced,
  );
  return database;
}

Map<String, dynamic> quoteData({List<Map<String, dynamic>>? items, String? customer}) => {
  'id': quoteId,
  'code': 'O1-000004',
  'card_number': 15,
  'seller_id': clerkId,
  'customer_id': customer,
  'total': 20,
  'items': items ??
      [
        {'line': 1, 'product_id': dipirona, 'quantity': 2, 'unit_price': 12, 'discount': 2.4, 'total': 21.6,
         'release': {'supervisor_id': supervisorId, 'reason': 'Cliente fiel'}},
        {'line': 2, 'product_id': soro, 'quantity': 1, 'unit_price': 5, 'discount': 0, 'total': 5, 'release': null},
        {'line': 3, 'product_id': '019a0000-0000-7000-8000-0000000000ee', 'quantity': 1, 'unit_price': 3, 'discount': 0, 'total': 3, 'release': null},
      ],
};

void main() {
  late FakeApi api;
  late LocalDatabase database;
  late FakePrinter printer;
  late DateTime now;
  late PosController controller;

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  setUp(() {
    api = FakeApi();
    database = seeded();
    printer = FakePrinter();
    now = synced.add(const Duration(minutes: 5));
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
      openQuotes: () => api.openQuotes(accessToken: 't'),
      findQuote: (key) => api.quote(accessToken: 't', key: key),
      clock: () => now,
    );
  });
  tearDown(() => database.close());

  Future<void> ready() async {
    await controller.login('3', '2468');
    controller.openShift(0);
  }

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');

  // Testes que não são da conferência: os itens do orçamento já conferidos.
  void conferAll() {
    for (final line in controller.cart.lines) {
      if (line.checkedMilli != null) line.checkedMilli = line.quantityMilli;
    }
  }

  test('puxa o orçamento: vendedor, cliente, preço de agora, desconto na mesma fração; sem estoque espera a liberação', () async {
    await ready();
    api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735'};
    api.quoteResponse['15'] = quoteData(customer: customerId);
    expect(await controller.loadQuote('15'), isTrue);
    expect(controller.seller?.id, clerkId);
    expect(controller.cart.customer?.name, 'Cliente Demonstração');
    expect([controller.cart.quoteId, controller.cart.quoteCode], [quoteId, 'O1-000004']);
    final line = controller.cart.lines.first;
    // Orçado a R$ 12 com 10% (liberado); hoje custa R$ 10: 2 x 10 = 20, desconto 10% = 2.
    expect([line.unitPriceCents, line.quantityMilli, line.discountCents, line.totalCents], [1000, 2000, 200, 1800]);
    expect(line.release?.supervisorName, 'Gerente Centro');
    // O soro sem estoque entra e espera a liberação; o item que não está no terminal fica de fora.
    final soro = controller.cart.lines.last;
    expect([soro.product.name, soro.needsStockRelease, soro.zeroStockRelease], ['Soro Fisiológico', true, null]);
    expect(controller.info, contains('Ficou de fora: item 3, que não está neste terminal.'));
    expect(controller.info, contains('1 item sem estoque precisa de liberação.'));
    controller.startPayment();
    expect([noticeCode(), controller.paying], ['FA760', false]);
    // O operador não tem a permissão; o gerente libera.
    expect(await controller.releasePendingStock('3', '2468'), isFalse);
    expect(noticeCode(), 'FA757');
    expect(await controller.releasePendingStock('2', '2468'), isTrue);
    expect([soro.needsStockRelease, soro.zeroStockRelease?.supervisorId], [false, supervisorId]);

    conferAll();
    controller.startPayment();
    controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
    await controller.finish();
    expect(controller.notice, isNull);
    final sale = database.nextOutboxBatch().lastWhere((item) => item.kind == 'sale').payload;
    expect(sale['quote_id'], quoteId);
    expect(sale['seller_id'], clerkId);
    expect(sale['customer_id'], customerId);
    expect((sale['items'] as List).first, containsPair('release', {'supervisor_id': supervisorId, 'reason': 'Cliente fiel'}));
    expect((sale['items'] as List).last, containsPair('zero_stock_release', containsPair('supervisor_id', supervisorId)));
    expect((sale['items'] as List).map((item) => (item as Map)['quote_id']), [quoteId, quoteId]);
    expect(printer.printed.values.last.map((l) => l.text), contains('Orçamento O1-000004'));
    expect(controller.cart.quoteId, isNull);
  });

  test('sem liberação, o desconto fica no que o operador dá sozinho', () async {
    await ready();
    api.quoteResponse['O1-000004'] = quoteData(items: [
      {'line': 1, 'product_id': dipirona, 'quantity': 1, 'unit_price': 10, 'discount': 1.5, 'total': 8.5, 'release': null},
    ]);
    expect(await controller.loadQuote('O1-000004'), isTrue);
    // 15% pedidos; o operador dá até 5%.
    expect(controller.cart.lines.single.discountCents, 50);
  });

  test('controlados do orçamento entram na venda; a receita é pedida ao finalizar, um por vez', () async {
    await ready();
    api.quoteResponse['15'] = quoteData(items: [
      {'line': 1, 'product_id': clonazepam, 'quantity': 1, 'unit_price': 24.5, 'discount': 0, 'total': 24.5, 'release': null},
      {'line': 2, 'product_id': diazepam, 'quantity': 2, 'unit_price': 18, 'discount': 0, 'total': 36, 'release': null},
      {'line': 3, 'product_id': dipirona, 'quantity': 1, 'unit_price': 10, 'discount': 0, 'total': 10, 'release': null},
    ]);
    await controller.loadQuote('15');
    expect(controller.cart.lines.map((line) => line.product.id), [clonazepam, diazepam, dipirona]);
    expect(controller.pendingControlled, isNull);
    conferAll();
    controller.startPayment();
    expect(controller.paying, isFalse);
    expect(controller.pendingControlled?.product.id, clonazepam);
    // Não vender tira o item e passa ao próximo controlado.
    controller.dropControlled();
    expect([controller.pendingControlled?.product.id, controller.pendingControlled?.quantityMilli], [diazepam, 2000]);
    // Voltar aos itens mantém o controlado na venda, ainda sem receita.
    controller.cancelControlled();
    expect([controller.pendingControlled, controller.paying], [null, false]);
    expect(controller.cart.lines.map((line) => line.product.id), [diazepam, dipirona]);
  });

  test('erros: venda em andamento, sem internet, orçamento que já virou venda', () async {
    await ready();
    controller.scan('7890000000017');
    expect(noticeCode(), 'FA881');
    await controller.identifySeller('3');
    controller.scan('7890000000017');
    expect(await controller.loadQuote('15'), isFalse);
    expect(noticeCode(), 'FA889');
    controller.remove(controller.cart.lines.single);
    api.quoteResponse['15'] = const ApiException('FA886');
    expect(await controller.loadQuote('15'), isFalse);
    expect([noticeCode(), controller.cart.quoteId], ['FA886', null]);
    api.quoteResponse['15'] = const ApiException('FA001');
    expect(await controller.loadQuote('15'), isFalse);
    expect(noticeCode(), 'FA890');
    expect(await controller.loadQuote('99'), isFalse);
    expect(noticeCode(), 'FA885');
  });

  test('ler o cupom no campo de leitura puxa o orçamento, mesmo antes do vendedor', () async {
    await ready();
    api.quoteResponse['O1-000004'] = quoteData();
    controller.scan('o1-000004');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(api.quoteKeys, ['O1-000004']);
    expect(controller.cart.quoteCode, 'O1-000004');
    expect(controller.seller?.id, clerkId);
  });

  test('recalcula a cada mudança: preço novo da loja, desconto na mesma fração, pagamento refeito', () async {
    await ready();
    await controller.identifySeller('3');
    controller.scan('7890000000017');
    final line = controller.cart.lines.single;
    controller.applyDiscount(line, 50);
    expect(line.totalCents, 950);
    controller.startPayment();
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: 950));
    // O preço muda na central e desce.
    database.applyPage(PullPage(format: 3, until: '11', items: [product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', 12)]), now: synced);
    controller.setQuantity(line, 2000);
    expect([line.unitPriceCents, line.discountCents, line.totalCents], [1200, 120, 2280]);
    expect(controller.cart.payments, isEmpty);
    expect(controller.info, 'O total mudou: refaça o pagamento.');
  });

  testWidgets('F3: lista dos pendentes e puxa com um toque', (tester) async {
    await tester.runAsync(ready);
    await tester.runAsync(() => controller.identifySeller('3'));
    api.openQuoteList = [
      {'id': quoteId, 'code': 'O1-000004', 'card_number': 15, 'seller_name': 'Balconista Ana', 'customer_name': null, 'total': 20, 'item_count': 3,
       'quoted_at': '2026-11-24T12:00:00Z', 'expires_at': '2026-11-25T03:00:00Z'},
      {'id': '019a0000-0000-7000-8000-0000000000fa', 'code': 'O1-000005', 'card_number': 16, 'seller_name': 'Gerente Centro', 'customer_name': 'Maria', 'total': 10,
       'item_count': 1, 'quoted_at': '2026-11-24T12:10:00Z', 'expires_at': '2026-11-25T03:00:00Z'},
    ];
    api.quoteResponse['O1-000004'] = quoteData();
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('scan-field')));
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quote-lookup')), findsOneWidget);
    expect(findTextContaining('Vendedor: Balconista Ana'), findsOneWidget);
    expect(find.byKey(const Key('quote-O1-000005')), findsOneWidget);
    // Filtra enquanto digita (vendedor, cliente, plaquinha ou código).
    await tester.enterText(find.byKey(const Key('quote-key')), 'ana');
    await tester.pump();
    expect(find.byKey(const Key('quote-O1-000005')), findsNothing);
    expect(tester.widget<ListTile>(find.byKey(const Key('quote-O1-000004'))).selected, isTrue);
    await tester.enterText(find.byKey(const Key('quote-key')), 'maria');
    await tester.pump();
    expect(find.byKey(const Key('quote-O1-000004')), findsNothing);
    await tester.enterText(find.byKey(const Key('quote-key')), '');
    await tester.pump();
    await tester.tap(find.byKey(const Key('quote-O1-000004')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quote-lookup')), findsNothing);
    expect(find.byKey(const Key('cart-quote')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('seller-name'))).data, caps('Balconista Ana'));
  });

  group('venda com entrega (Flow)', () {
    test('endereço do cadastro numa linha', () {
      expect(SaleCustomer.addressOf({'street': ' Rua A ', 'street_number': '10', 'complement': 'ap 2', 'district': 'Centro', 'city': 'Curitiba', 'state': 'PR'}),
          'Rua A, 10 - ap 2 - Centro - Curitiba/PR');
      expect(SaleCustomer.addressOf({'street': 'Rua B', 'city': 'Curitiba'}), 'Rua B - Curitiba');
      expect(SaleCustomer.addressOf({'street': '  ', 'city': null}), isNull);
    });

    test('marca a entrega, confere os dados e sobe depois da venda; o comprovante mostra', () async {
      await ready();
      expect(controller.canDeliver, isFalse);
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      expect(controller.canDeliver, isTrue);
      String? code() => noticeCode();
      for (final (address, phone, contact, note) in [
        ('Rua', '', '', ''), ('   ', '', '', ''), ('x' * 501, '', '', ''), ('Rua A, 10', '123', '', ''),
        ('Rua A, 10', '(41) 9999-99999-9', '', ''), ('Rua A, 10', '', 'x' * 121, ''), ('Rua A, 10', '', '', 'x' * 501),
      ]) {
        expect(controller.setDelivery(address: address, phone: phone, contactName: contact, note: note), isFalse);
        expect(code(), 'FA667');
        expect(controller.cart.delivery, isNull);
      }
      expect(controller.setDelivery(address: ' Rua das  Flores, 10 ', contactName: ' Joana ', phone: '(41) 99999-0000', note: ' Portão azul '), isTrue);
      expect(controller.notice, isNull);
      final delivery = controller.cart.delivery!;
      expect([delivery.address, delivery.contactName, delivery.phone, delivery.note], ['Rua das Flores, 10', 'Joana', '41999990000', 'Portão azul']);
      expect(delivery.summary, 'Entrega normal: Rua das Flores, 10 · Joana · (41) 99999-0000 · obs.: Portão azul');
      controller.clearDelivery();
      expect(controller.cart.delivery, isNull);
      expect(controller.setDelivery(address: 'Rua das Flores, 10'), isTrue);
      expect(controller.cart.delivery!.phone, isNull);

      controller.startPayment();
      expect(controller.canDeliver, isFalse);
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.totalCents));
      await controller.finish();
      expect(controller.notice, isNull);
      final batch = database.nextOutboxBatch();
      final saleItem = batch.lastWhere((item) => item.kind == 'sale');
      final deliveryItem = batch.lastWhere((item) => item.kind == 'sale_delivery');
      expect(batch.indexOf(deliveryItem), greaterThan(batch.indexOf(saleItem)));
      expect(deliveryItem.payload, {
        'sale_id': saleItem.payload['id'], 'address': 'Rua das Flores, 10', 'reference': null, 'contact_name': null, 'phone': null,
        'note': null, 'mode': 'normal', 'fee': '0.00', 'payment_on_delivery': false,
      });
      expect(printer.printed.values.last.map((l) => l.text), contains('Entrega normal: Rua das Flores, 10'));
      expect(controller.info, contains('Entrega a caminho do Flow.'));
      expect(controller.cart.delivery, isNull);
      // Venda seguinte sem entrega não sobe entrega.
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      controller.startPayment();
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.totalCents));
      await controller.finish();
      expect(database.nextOutboxBatch().where((item) => item.kind == 'sale_delivery'), hasLength(1));
    });

    test('taxa vira o item da taxa com o valor da entrega; agendada precisa da hora; sem o produto da taxa, avisa', () async {
      await ready();
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      expect(controller.cart.totalCents, 1000);
      final when = now.add(const Duration(days: 1));
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', mode: 'scheduled')), isFalse);
      expect(noticeCode(), 'FA667');
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', mode: 'express', feeCents: 750, feeSource: 'flow')), isTrue);
      final fee = controller.cart.lines.singleWhere((l) => l.deliveryFee);
      expect([fee.product.id, fee.unitPriceCents, controller.cart.totalCents], [deliveryFee, 750, 1750]);
      // O recálculo de preços não mexe na taxa; trocar a taxa troca o item.
      controller.reprice();
      expect(fee.unitPriceCents, 750);
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', mode: 'scheduled', scheduledFor: when, feeCents: 500)), isTrue);
      expect(controller.cart.lines.where((l) => l.deliveryFee).single.unitPriceCents, 500);
      expect(controller.cart.delivery!.feeSource, 'manual');
      // Sem taxa: sem o item.
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10')), isTrue);
      expect(controller.cart.lines.where((l) => l.deliveryFee), isEmpty);
      // Tirar a entrega tira a taxa.
      controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', feeCents: 300));
      controller.clearDelivery();
      expect(controller.cart.lines.where((l) => l.deliveryFee), isEmpty);
      expect(controller.cart.totalCents, 1000);
    });

    test('pagar na entrega: a forma combinada fecha a venda e vai na nota; o dinheiro fica fora da gaveta', () async {
      await ready();
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      // Forma combinada que não fecha com o total da taxa, método que o entregador não recebe e troco menor.
      for (final planned in [
        [(method: PaymentMethod.cash, cents: 1000)],
        [(method: PaymentMethod.agreement, cents: 1500)],
      ]) {
        expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', feeCents: 500, onDelivery: true, planned: planned)), isFalse);
        expect(noticeCode(), 'FA683');
      }
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', feeCents: 500, onDelivery: true,
          planned: const [(method: PaymentMethod.cash, cents: 1500)], changeForCents: 1000)), isFalse);
      final drawer = database.cashInDrawerCents(controller.session!.id);
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', feeCents: 500, onDelivery: true,
          planned: const [(method: PaymentMethod.cash, cents: 1000), (method: PaymentMethod.pix, cents: 500)], changeForCents: 5000)), isTrue);
      controller.startPayment();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notice, isNull);
      final batch = database.nextOutboxBatch();
      final sale = batch.lastWhere((item) => item.kind == 'sale');
      expect((sale.payload['payments']! as List).map((p) => [(p as Map)['method'], p['amount']]), [['cash', 10.0], ['pix', 5.0]]);
      expect(batch.lastWhere((item) => item.kind == 'sale_delivery').payload,
          allOf(containsPair('payment_on_delivery', true), containsPair('change_for', '50.00'), containsPair('fee', '5.00')));
      // O dinheiro a receber não entra; o troco (R$ 50 para R$ 10) sai com o entregador.
      expect(database.cashInDrawerCents(controller.session!.id), drawer - 4000);
    });

    test('pagar na entrega: item depois da entrega; uma forma acompanha o total, duas pedem ajuste', () async {
      await ready();
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      // Duas formas: o total mudou, o caixa ajusta.
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', feeCents: 500, onDelivery: true,
          planned: const [(method: PaymentMethod.cash, cents: 1000), (method: PaymentMethod.pix, cents: 500)])), isTrue);
      controller.scan('7890000000017');
      controller.startPayment();
      await Future<void>.delayed(Duration.zero);
      expect(noticeCode(), 'FA683');
      // Uma forma (dinheiro, troco para R$ 20): passa a ser o total novo, e o troco para continua.
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua A, 10', feeCents: 500, onDelivery: true,
          planned: const [(method: PaymentMethod.cash, cents: 2500)], changeForCents: 3000)), isTrue);
      controller.scan('7890000000017');
      expect(controller.cart.totalCents, 3500);
      controller.startPayment();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notice, isNull);
      final batch = database.nextOutboxBatch();
      final sale = batch.lastWhere((item) => item.kind == 'sale');
      expect((sale.payload['payments']! as List).map((p) => [(p as Map)['method'], p['amount']]), [['cash', 35.0]]);
      // O troco para (R$ 30) não cobre mais o dinheiro (R$ 35): sai da entrega.
      expect(batch.lastWhere((item) => item.kind == 'sale_delivery').payload.containsKey('change_for'), isFalse);
    });

    test('baixa: como combinado ou com o que mudou; o troco e o dinheiro voltam à gaveta; de outro turno, inicia na central', () async {
      final claims = <String>[];
      Object? claimAnswer;
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
        fetchDeliveries: () async => {'deliveries': [], 'flow_orders': []},
        claimDelivery: (id, session) async {
          claims.add('$id@$session');
          final answer = claimAnswer;
          if (answer is ApiException) throw answer;
          return {'id': id};
        },
      );
      await ready();
      final session = controller.session!.id;
      final drawer = database.cashInDrawerCents(session);
      Map<String, dynamic> item(String id, {String? saleSession, String? settleSession}) => {
        'id': id, 'sale_code': '1-000001', 'due': 23, 'change_out': 77, 'sale_session_id': saleSession ?? session,
        'settle_session_id': settleSession, 'settled_at': null, 'payment_on_delivery': true,
        'planned': [{'method': 'cash', 'amount': 23}],
      };
      // Soma errada ou forma que o entregador não recebe.
      expect(await controller.settleDelivery(item('d1'), const [(method: PaymentMethod.cash, cents: 2000)]), 'FA689');
      expect(await controller.settleDelivery(item('d1'), const [(method: PaymentMethod.agreement, cents: 2300)]), 'FA689');
      // Do próprio turno: baixa direto, sem pedir à central.
      expect(await controller.settleDelivery(item('d1'), const [(method: PaymentMethod.cash, cents: 2300)]), isNull);
      expect(claims, isEmpty);
      final settled = database.nextOutboxBatch().lastWhere((i) => i.kind == 'delivery_settlement');
      expect(settled.payload, {
        'sale_delivery_id': 'd1', 'cash_session_id': session, 'operator_id': controller.operator!.id,
        'settled_at': now.toUtc().toIso8601String(), 'receipts': [{'method': 'cash', 'amount': '23.00'}],
      });
      expect(database.cashInDrawerCents(session), drawer + 7700 + 2300);
      // De outro turno (fechado): inicia na central; com outro caixa, a central recusa.
      expect(await controller.settleDelivery(item('d2', saleSession: 'outro'), const [(method: PaymentMethod.pix, cents: 2300)]), isNull);
      expect(claims, ['d2@$session']);
      expect(database.cashInDrawerCents(session), drawer + 7700 + 2300 + 7700);
      claimAnswer = const ApiException('FA685');
      expect(await controller.settleDelivery(item('d3', saleSession: 'outro'), const [(method: PaymentMethod.cash, cents: 2300)]), 'FA685');
      claimAnswer = const ApiException('FA001');
      expect(await controller.settleDelivery(item('d4', saleSession: 'outro'), const [(method: PaymentMethod.cash, cents: 2300)]), 'FA984');
      // Já baixada.
      expect(await controller.settleDelivery({...item('d5'), 'settled_at': '2026-11-30T10:00:00Z'}, const [(method: PaymentMethod.cash, cents: 2300)]), 'FA687');
      // Baixada aqui, antes de subir (a lista da central ainda não sabe): não baixa de novo nem soma na gaveta.
      final before = database.cashInDrawerCents(session);
      final queued = database.nextOutboxBatch().where((i) => i.kind == 'delivery_settlement').length;
      expect(await controller.settleDelivery(item('d1'), const [(method: PaymentMethod.cash, cents: 2300)]), 'FA687');
      expect(database.cashInDrawerCents(session), before);
      expect(database.nextOutboxBatch().where((i) => i.kind == 'delivery_settlement'), hasLength(queued));
      // Venda de outro caixa com o turno aberto: só ele baixa; nem pergunta à central.
      claims.clear();
      expect(await controller.settleDelivery({...item('d6', saleSession: 'outro'), 'sale_session_open': true}, const [(method: PaymentMethod.cash, cents: 2300)]), 'FA685');
      expect(claims, isEmpty);
      expect(controller.deliveryWithOtherCashier({...item('d6', saleSession: 'outro'), 'sale_session_open': true}), isTrue);
      expect(controller.deliveryWithOtherCashier({...item('d6', saleSession: 'outro'), 'sale_session_open': false}), isFalse);
      expect(controller.deliveryWithOtherCashier(item('d7', settleSession: 'outro')), isTrue);
      expect(controller.deliveryWithOtherCashier(item('d8', settleSession: session)), isFalse);
    });

    testWidgets('tela de entregas (Ctrl+E): situação do Flow, a receber e baixar como combinado', (tester) async {
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
        fetchDeliveries: () async => {
          'deliveries': [
            {'id': 'd1', 'sale_code': '1-000010', 'total': 23, 'customer_name': 'Cliente Demonstração', 'address': 'Rua A, 10',
             'mode': 'express', 'status': 'sent', 'flow_status': 'out_for_delivery', 'route_code': 'R-7', 'driver_name': 'Carlos',
             'payment_on_delivery': true, 'due': 23,
             'change_out': 77, 'planned': [{'method': 'cash', 'amount': 23}], 'sale_session_id': null, 'settle_session_id': null,
             'settled_at': null, 'receipts': []},
            {'id': 'd2', 'sale_code': '1-000011', 'total': 15, 'address': 'Rua B, 20', 'mode': 'normal', 'status': 'sent',
             'flow_status': 'assigned', 'driver_name': 'Ana',
             'payment_on_delivery': false, 'due': 0, 'change_out': 0, 'planned': [], 'settled_at': null},
          ],
          'flow_orders': [
            {'sale_id': 's9', 'sale_code': '1-000012', 'order': 'PED-9', 'total': 30, 'prepaid': true, 'address': 'Rua C, 3'},
          ],
        },
        claimDelivery: (id, session) async => {'id': id},
      );
      await tester.runAsync(ready);
      await tester.binding.setSurfaceSize(const Size(1500, 1200));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('deliveries-dialog')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('deliveries-status-d1'))).data, caps('Saiu para entrega'));
      expect(tester.widget<Text>(find.byKey(const Key('deliveries-route-d1'))).data, caps('Romaneio R-7 · entregador: Carlos'));
      expect(tester.widget<Text>(find.byKey(const Key('deliveries-status-d2'))).data, caps('No romaneio, aguardando a saída'));
      expect(tester.widget<Text>(find.byKey(const Key('deliveries-route-d2'))).data, caps('entregador: Ana'));
      expect(findTextContaining('Troco com o entregador: R\$ 77,00'), findsOneWidget);
      expect(findText('Pago na loja'), findsOneWidget);
      expect(findTextContaining('Pago no Flow'), findsOneWidget);
      // Turno da venda fechado (outro): a baixa inicia na central e conclui.
      await tester.tap(find.byKey(const Key('deliveries-settle-d1')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('deliveries-done')), findsOneWidget);
      expect(find.byKey(const Key('deliveries-settle-d1')), findsNothing);
      expect(database.nextOutboxBatch().where((i) => i.kind == 'delivery_settlement'), hasLength(1));
      // Atualizar antes de a baixa subir: a central ainda manda sem baixa, mas aqui já está finalizada.
      await tester.tap(find.byKey(const Key('deliveries-refresh')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('deliveries-settle-d1')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('deliveries-situation-d1')), matching: findText('Finalizada neste caixa (a central confirma na sincronização)')), findsOneWidget);
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('problema do Flow: o aviso aparece; endereço se corrige no caixa e vai no formato do mapa; o da loja só avisa', (tester) async {
      final sent = <Map<String, Object?>>[];
      Object answer = {'outcome': 'sent'};
      final row = {
        'id': 'd1', 'sale_code': '1-000027', 'total': 23, 'address': 'Avenida Fredolin Wolf - Pilarzinho - Curitiba/PR', 'mode': 'normal',
        'status': 'sent', 'external_id': 'FE-11', 'payment_on_delivery': false, 'due': 0, 'change_out': 0, 'planned': [], 'settled_at': null,
        'customer_id': null,
        'problem': {'code': 'ADDRESS_NOT_FOUND', 'fixed_in': 'farmaerp', 'message': 'O endereço do cliente não foi encontrado no mapa.',
                    'fix': 'Confira a rua e o número.', 'detail': null},
      };
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
        fetchDeliveries: () async => {
          'deliveries': [
            row,
            {...row, 'id': 'd2', 'sale_code': '1-000028', 'problem': {'code': 'CALL_FAILED', 'fixed_in': 'flow', 'message': 'Não deu para chamar o entregador.',
              'fix': null, 'detail': 'Sem entregador livre'}},
          ],
          'flow_orders': [],
        },
        claimDelivery: (id, session) async => {'id': id},
        correctDeliveryAddress: (id, userId, address, reference) async {
          sent.add({'id': id, 'userId': userId, 'address': address, 'reference': reference});
          final reply = answer;
          if (reply is ApiException) throw reply;
          return reply as Map<String, dynamic>;
        },
      );
      await tester.runAsync(ready);
      await tester.binding.setSurfaceSize(const Size(1500, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('deliveries-problem-d1')), findsOneWidget);
      expect(findTextContaining('O ENDEREÇO DO CLIENTE NÃO FOI ENCONTRADO NO MAPA'), findsOneWidget);
      // O da loja (no Flow): só o aviso, com o detalhe; sem o botão.
      expect(find.byKey(const Key('deliveries-fix-address-d2')), findsNothing);
      expect(findTextContaining('A CORREÇÃO É DA LOJA, NO FLOW'), findsOneWidget);
      expect(findTextContaining('DETALHE: SEM ENTREGADOR LIVRE'), findsOneWidget);

      Future<void> fill() async {
        await tester.tap(find.byKey(const Key('deliveries-fix-address-d1')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('fix-address-dialog')), findsOneWidget);
        // Sem número não manda.
        await tester.enterText(find.byKey(const Key('fix-address-street')), 'Avenida Fredolin Wolf');
        await tester.enterText(find.byKey(const Key('fix-address-district')), 'Pilarzinho');
        await tester.enterText(find.byKey(const Key('fix-address-city')), 'Curitiba');
        await tester.enterText(find.byKey(const Key('fix-address-uf')), 'PR');
        await tester.enterText(find.byKey(const Key('fix-address-complement')), 'Apto 12');
        await tester.enterText(find.byKey(const Key('fix-address-reference')), 'Portão azul');
        await tester.tap(find.byKey(const Key('fix-address-confirm')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('fix-address-dialog')), findsOneWidget);
        await tester.enterText(find.byKey(const Key('fix-address-streetNumber')), '1234');
        await tester.tap(find.byKey(const Key('fix-address-confirm')));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pumpAndSettle();
      }

      // O Flow diz que a entrega foi cancelada: avisa, nada muda.
      answer = const ApiException('FA013');
      await fill();
      expect(findTextContaining('CANCELADA OU IGNORADA NO FLOW'), findsOneWidget);
      answer = {'outcome': 'sent'};
      await fill();
      expect(sent.last, {
        'id': 'd1', 'userId': controller.operator!.id, 'address': 'AVENIDA FREDOLIN WOLF, 1234, PILARZINHO, CURITIBA, PR', 'reference': 'APTO 12. Ref.: PORTÃO AZUL',
      });
      expect(findTextContaining('ENVIADO AO FLOW, QUE PROCURA DE NOVO NO MAPA'), findsOneWidget);
    });

    test('orçamento marca a entrega e leva ao caixa; o caixa recebe a forma e a taxa combinadas', () async {
      database.close();
      database = seeded(profile: 'quote');
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
      );
      await controller.login('3', '2468');
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      expect(controller.canDeliver, isTrue);
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua das Flores, 10', feeCents: 600, onDelivery: true,
          planned: const [(method: PaymentMethod.creditCard, cents: 1600)])), isTrue);
      expect(await controller.finishQuote(printCoupon: false), isTrue);
      final batch = database.nextOutboxBatch();
      final quote = batch.lastWhere((item) => item.kind == 'quote');
      final delivery = batch.lastWhere((item) => item.kind == 'quote_delivery');
      expect(batch.indexOf(delivery), greaterThan(batch.indexOf(quote)));
      expect(delivery.payload['quote_id'], quote.payload['id']);
      expect(delivery.payload['delivery'], allOf(containsPair('fee', '6.00'), containsPair('payment_on_delivery', true),
          containsPair('payments', [{'method': 'credit_card', 'amount': '16.00'}])));
      expect((quote.payload['items']! as List).map((i) => (i as Map)['product_id']), [dipirona, deliveryFee]);
    });

    test('caixa puxa o orçamento com entrega: a taxa fica com o valor combinado', () async {
      await ready();
      api.quoteResponse['O1-000099'] = {
        'id': '019a0000-0000-7000-8000-0000000000fd', 'code': 'O1-000099', 'card_number': null, 'seller_id': clerkId, 'customer_id': null,
        'total': 16, 'source': 'pdv',
        'delivery': {'address': 'Rua das Flores, 10', 'mode': 'express', 'fee': 6, 'fee_source': 'flow', 'payment_on_delivery': true,
                     'payments': [{'method': 'credit_card', 'amount': 16}]},
        'items': [
          {'line': 1, 'product_id': dipirona, 'quantity': 1, 'unit_price': 10, 'discount': 0, 'total': 10, 'release': null},
          {'line': 2, 'product_id': deliveryFee, 'quantity': 1, 'unit_price': 6, 'discount': 0, 'total': 6, 'release': null},
        ],
      };
      expect(await controller.loadQuote('O1-000099'), isTrue);
      expect(controller.cart.delivery, isNotNull);
      expect(controller.cart.delivery!.mode, 'express');
      expect(controller.cart.lines.singleWhere((l) => l.deliveryFee).unitPriceCents, 600);
      expect(controller.cart.totalCents, 1600);
      expect(controller.cart.delivery!.planned.single.method, PaymentMethod.creditCard);
    });

    test('autoatendimento também marca entrega', () async {
      database.close();
      database = seeded(profile: 'self_service');
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
      );
      await ready();
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      expect(controller.canDeliver, isTrue);
      expect(controller.setDelivery(address: 'Rua das Flores, 10'), isTrue);
    });

    test('pedido de entrega do Flow já entra como entrega, com o endereço e o contato; o caixa ajusta; retirada não', () async {
      await ready();
      api.quoteResponse['F000012'] = {
        'id': '019a0000-0000-7000-8000-0000000000fb', 'code': 'F000012', 'card_number': null, 'seller_id': null, 'customer_id': null,
        'total': 10, 'source': 'flow', 'fulfillment': 'delivery', 'delivery_address': 'Rua A, 100', 'prepaid': false,
        'contact_name': 'Joana', 'contact_phone': '41999990000', 'customer_note': 'Portão azul',
        'items': [{'line': 1, 'product_id': dipirona, 'quantity': 1, 'unit_price': 10, 'discount': 0, 'total': 10, 'release': null}],
      };
      expect(await controller.loadQuote('F000012'), isTrue);
      final delivery = controller.cart.delivery!;
      expect([delivery.address, delivery.contactName, delivery.phone, delivery.note, delivery.onDelivery], ['Rua A, 100', 'Joana', '41999990000', 'Portão azul', false]);
      expect(controller.canDeliver, isTrue);
      expect(controller.setDelivery(address: 'Rua das Flores, 10'), isTrue);
      expect(controller.cart.delivery!.address, 'Rua das Flores, 10');
      for (final line in controller.cart.lines) {
        if (line.checkedMilli != null) line.checkedMilli = line.quantityMilli;
      }
      controller.startPayment();
      controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
      await controller.finish();
      expect(controller.notice, isNull);
      final sent = database.nextOutboxBatch();
      expect(sent.map((item) => item.kind), containsAllInOrder(['sale', 'sale_delivery']));
      expect(sent.firstWhere((item) => item.kind == 'sale_delivery').payload['address'], 'Rua das Flores, 10');
      // Retirada: venda de balcão.
      api.quoteResponse['F000013'] = {
        ...api.quoteResponse['F000012']! as Map<String, dynamic>,
        'id': '019a0000-0000-7000-8000-0000000000fc', 'code': 'F000013', 'fulfillment': 'pickup', 'delivery_address': null,
      };
      expect(await controller.loadQuote('F000013'), isTrue);
      expect(controller.cart.delivery, isNull);
    });

    test('taxa pelo Flow: a resposta vira a taxa; sem resposta, pede a taxa digitada', () async {
      final asked = <Map<String, Object?>>[];
      Object? answer;
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
        deliveryFeeQuote: (data) async {
          asked.add(data);
          final current = answer;
          if (current is ApiException) throw current;
          return current! as Map<String, dynamic>;
        },
      );
      await ready();
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      answer = {'fee': '7.50'};
      expect(await controller.quoteDeliveryFee(mode: 'express', address: 'Rua A, 10'), (cents: 750, code: null));
      expect(asked.single, {'total': '10.00', 'paymentType': 'cash', 'mode': 'express', 'address': 'Rua A, 10', 'scheduledFor': null});
      answer = const ApiException('FA684');
      expect(await controller.quoteDeliveryFee(mode: 'normal', address: 'Rua A, 10'), (cents: null, code: 'FA684'));
      answer = const ApiException('FA670');
      expect((await controller.quoteDeliveryFee(mode: 'normal', address: 'Rua A, 10')).code, 'FA670');
      answer = {'fee': 'grátis'};
      expect((await controller.quoteDeliveryFee(mode: 'normal', address: 'Rua A, 10')).code, 'FA684');
    });

    testWidgets('F5 abre a entrega com os endereços do cliente; a taxa digitada e pagar na entrega', (tester) async {
      await tester.runAsync(ready);
      api.customerData[customerId] = {
        'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'phone': '41988887777',
        'addresses': [
          {'id': 'a1', 'label': 'work', 'street': 'Av. Sete', 'street_number': '700', 'city': 'Curitiba', 'state': 'PR', 'is_primary': true},
        ],
        'phones': [{'id': 'p1', 'label': 'mobile', 'number': '41988887777', 'whatsapp': true, 'is_primary': true}],
      };
      await tester.runAsync(() => controller.selectCustomer(customerId));
      await tester.runAsync(() => controller.identifySeller('3'));
      controller.scan('7890000000017');
      await tester.binding.setSurfaceSize(const Size(1500, 1400));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-dialog')), findsOneWidget);
      // O endereço do cliente já vem escolhido; o telefone também.
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('delivery-address-a1'))).selected, isTrue);
      expect(tester.widget<TextField>(find.byKey(const Key('delivery-phone'))).controller!.text, '41988887777');
      // Pagar na entrega é o padrão, em dinheiro pelo total.
      expect(tester.widget<SegmentedButton<bool>>(find.byKey(const Key('delivery-payment'))).selected, {true});
      expect(tester.widget<TextField>(find.byKey(const Key('delivery-amount-cash'))).controller!.text, '10,00');
      // Sem a taxa decidida, não salva, e o que falta aparece no alto.
      await tester.tap(find.byKey(const Key('delivery-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-fee-error')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('delivery-missing'))).data, contains(caps('Calcule a taxa no Flow')));
      // O Flow não responde (sem a ligação neste teste): pede a taxa digitada, e o dinheiro acompanha.
      await tester.tap(find.byKey(const Key('delivery-fee-flow')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-fee-message')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('delivery-fee-manual')), '5,00');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(find.byKey(const Key('delivery-amount-cash'))).controller!.text, '15,00');
      expect(find.byKey(const Key('delivery-missing')), findsNothing);
      await tester.enterText(find.byKey(const Key('delivery-change-for')), '50');
      await tester.tap(find.byKey(const Key('delivery-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-dialog')), findsNothing);
      expect(controller.cart.delivery!.address, contains('Av. Sete, 700'));
      expect(controller.cart.delivery!.onDelivery, isTrue);
      expect(controller.cart.totalCents, 1500);
      expect(find.text(caps('Finalizar: pagar na entrega (F10)')), findsOneWidget);
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('endereço do cliente sem número pede o número (ou Sem número); a linha vai no formato do mapa e o complemento na referência', (tester) async {
      await tester.runAsync(ready);
      api.customerData[customerId] = {
        'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'phone': '41988887777',
        'addresses': [
          {'id': 'a1', 'label': 'home', 'street': 'Av. Sete', 'street_number': null, 'complement': 'Apto 12', 'district': 'Centro',
           'city': 'Curitiba', 'state': 'PR', 'postal_code': '80000000', 'reference': 'Portão azul', 'is_primary': true},
        ],
        'phones': [{'id': 'p1', 'label': 'mobile', 'number': '41988887777', 'whatsapp': true, 'is_primary': true}],
      };
      await tester.runAsync(() => controller.selectCustomer(customerId));
      await tester.runAsync(() => controller.identifySeller('3'));
      controller.scan('7890000000017');
      await tester.binding.setSurfaceSize(const Size(1500, 1400));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-number')), findsOneWidget);
      await tester.tap(find.byKey(const Key('delivery-fee-flow')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('delivery-fee-manual')), '0');
      await tester.enterText(find.byKey(const Key('delivery-contact')), '');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('delivery-save')));
      await tester.pumpAndSettle();
      final missing = tester.widget<Text>(find.byKey(const Key('delivery-missing'))).data!;
      expect(missing, contains(caps('Informe o número da casa (ou Sem número)')));
      expect(missing, contains(caps('Informe quem recebe a entrega')));
      await tester.tap(find.byKey(const Key('delivery-no-number')));
      await tester.enterText(find.byKey(const Key('delivery-contact')), 'Joana');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('delivery-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-dialog')), findsNothing);
      final delivery = controller.cart.delivery!;
      expect([delivery.address, delivery.reference, delivery.contactName], ['Av. Sete, S/N, Centro, Curitiba, PR, 80000-000', 'Apto 12. Ref.: Portão azul', 'JOANA']);
      await tester.binding.setSurfaceSize(null);
    });

    test('a taxa de entrega não entra à mão (leitura ou busca), só pela entrega', () async {
      await ready();
      await controller.identifySeller('3');
      controller.scan('2000000000992');
      expect([noticeCode(), controller.cart.isEmpty], ['FA618', true]);
      controller.add(database.saleProductById(deliveryFee)!);
      expect([noticeCode(), controller.cart.isEmpty], ['FA618', true]);
      // Pela entrega, entra uma vez só.
      controller.scan('7890000000017');
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua das Flores, 10', contactName: 'Joana', feeCents: 500, feeSource: 'manual')), isTrue);
      expect(controller.cart.lines.where((line) => line.product.id == deliveryFee), hasLength(1));
      expect(controller.applyDelivery(SaleDelivery(address: 'Rua das Flores, 10', contactName: 'Joana', feeCents: 700, feeSource: 'manual')), isTrue);
      expect(controller.cart.lines.where((line) => line.product.id == deliveryFee).map((line) => line.unitPriceCents), [700]);
    });

    testWidgets('a entrega cabe na tela sem rolagem (1366 x 768), com o endereço novo aberto', (tester) async {
      await tester.runAsync(ready);
      await tester.runAsync(() => controller.identifySeller('3'));
      controller.scan('7890000000017');
      await tester.binding.setSurfaceSize(const Size(1366, 768));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-address-new')), findsOneWidget);
      final body = find.descendant(of: find.byKey(const Key('pdv-window')), matching: find.byType(Scrollable)).first;
      expect(tester.state<ScrollableState>(body).position.maxScrollExtent, 0);
      // Com a mensagem do que falta, ainda cabe.
      await tester.tap(find.byKey(const Key('delivery-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('delivery-missing')), findsOneWidget);
      expect(tester.state<ScrollableState>(body).position.maxScrollExtent, 0);
      await tester.binding.setSurfaceSize(null);
    });
  });

  group('pedido do Flow', () {
    const flowQuote = '019a0000-0000-7000-8000-0000000000fb';
    Map<String, dynamic> flow({bool delivery = true, bool prepaid = false}) => {
      'id': flowQuote, 'code': 'F000012', 'card_number': null, 'seller_id': null, 'customer_id': null, 'total': 20,
      'source': 'flow', 'fulfillment': delivery ? 'delivery' : 'pickup', 'delivery_address': delivery ? 'Rua das Flores, 10' : null,
      'prepaid': prepaid, 'customer_note': delivery ? 'Portão azul' : null, 'contact_name': 'Joana', 'contact_phone': '41999990000',
      'items': [
        {'line': 1, 'product_id': dipirona, 'quantity': 2, 'unit_price': 10, 'discount': 0, 'total': 20, 'release': null},
      ],
    };

    test('entra como orçamento sem vendedor, com a entrega e o pagamento à vista do caixa até concluir', () async {
      await ready();
      api.quoteResponse['F000012'] = flow();
      expect(await controller.loadQuote('F000012'), isTrue);
      expect([controller.cart.quoteId, controller.cart.quoteCode, controller.cart.customer], [flowQuote, 'F000012', null]);
      expect(controller.cart.orderNote,
          'Pedido do Flow F000012 · entregar em Rua das Flores, 10 · pagamento na loja ou na entrega · Joana, (41) 99999-0000 · obs.: Portão azul');
      expect(controller.cart.lines.single.totalCents, 2000);
      conferAll();
      controller.startPayment();
      controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
      await controller.finish();
      expect(controller.notice, isNull);
      expect(database.nextOutboxBatch().lastWhere((item) => item.kind == 'sale').payload['quote_id'], flowQuote);
      // A venda concluída limpa o resumo do pedido.
      expect(controller.cart.orderNote, isNull);
    });

    test('retirada já paga; orçamento do PDV não tem resumo', () async {
      await ready();
      api.quoteResponse['F000012'] = flow(delivery: false, prepaid: true);
      expect(await controller.loadQuote('F000012'), isTrue);
      expect(controller.cart.orderNote, 'Pedido do Flow F000012 · retirada na loja · já pago no Flow · Joana, (41) 99999-0000');
      controller.cart.clear();
      expect(controller.cart.orderNote, isNull);
      api.quoteResponse['15'] = quoteData();
      expect(await controller.loadQuote('15'), isTrue);
      expect(controller.cart.orderNote, isNull);
    });

    testWidgets('na lista aparece como pedido do Flow, sem vendedor; o código F digitado puxa direto', (tester) async {
      await tester.runAsync(ready);
      await tester.runAsync(() => controller.identifySeller('3'));
      api.openQuoteList = [
        {'id': flowQuote, 'code': 'F000012', 'card_number': null, 'seller_name': null, 'customer_name': 'Joana', 'total': 20, 'item_count': 1,
         'quoted_at': '2026-11-24T12:00:00Z', 'expires_at': '2026-11-25T03:00:00Z', 'source': 'flow', 'fulfillment': 'delivery', 'prepaid': true},
        {'id': quoteId, 'code': 'O1-000004', 'card_number': 15, 'seller_name': 'Balconista Ana', 'customer_name': null, 'total': 20, 'item_count': 3,
         'quoted_at': '2026-11-24T12:10:00Z', 'expires_at': '2026-11-25T03:00:00Z', 'source': 'pdv', 'fulfillment': null, 'prepaid': false},
      ];
      api.quoteResponse['F000012'] = flow();
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.tap(find.byKey(const Key('scan-field')));
      await tester.sendKeyEvent(LogicalKeyboardKey.f3);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      final subtitle = find.descendant(of: find.byKey(const Key('quote-F000012')), matching: findTextContaining('Pedido do Flow · entrega · já pago'));
      expect(subtitle, findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('quote-F000012')), matching: findTextContaining('Vendedor')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('quote-O1-000004')), matching: findTextContaining('Vendedor: Balconista Ana')), findsOneWidget);
      // Digitar o código F e Enter puxa esse, mesmo com outro marcado na lista.
      await tester.enterText(find.byKey(const Key('quote-key')), 'f000012');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('quote-lookup')), findsNothing);
      expect(find.byKey(const Key('cart-order-note')), findsOneWidget);
      expect(controller.cart.quoteCode, 'F000012');
      await tester.binding.setSurfaceSize(null);
    });
  });

  group('parte C: orçamentos juntados e estoque negativo', () {
    const secondQuote = '019a0000-0000-7000-8000-0000000000fa';
    Map<String, dynamic> second({String? customer = customerId}) => {
      'id': secondQuote, 'code': 'O1-000005', 'card_number': 16, 'seller_id': supervisorId, 'customer_id': customer, 'total': 10,
      'items': [
        {'line': 1, 'product_id': dipirona, 'quantity': 1, 'unit_price': 10, 'discount': 0, 'total': 10, 'release': null},
      ],
    };
    final simple = [
      {'line': 1, 'product_id': dipirona, 'quantity': 2, 'unit_price': 10, 'discount': 0, 'total': 20, 'release': null},
    ];

    test('junta dois orçamentos: cada item com o vendedor e o orçamento dele; o cliente do primeiro que tem cliente', () async {
      await ready();
      api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735'};
      api.quoteResponse['O1-000004'] = quoteData(items: simple);
      api.quoteResponse['O1-000005'] = second();
      // O mesmo orçamento duas vezes (plaquinha e código) conta uma vez.
      api.quoteResponse['15'] = quoteData(items: simple);
      expect(await controller.loadQuotes(['O1-000004', '15', 'O1-000005']), isTrue);
      expect(controller.seller?.id, clerkId);
      expect(controller.cart.customer?.name, 'Cliente Demonstração');
      expect([controller.cart.quoteId, controller.cart.quoteCode], [quoteId, 'O1-000004, O1-000005']);
      expect(controller.info, startsWith('Orçamentos O1-000004, O1-000005 carregados.'));
      final lines = controller.cart.lines;
      expect(lines.map((line) => [line.quantityMilli, line.sellerId, line.quoteId]).toList(), [
        [2000, clerkId, quoteId],
        [1000, supervisorId, secondQuote],
      ]);
      expect(lines.last.warnings, contains('Vendedor: Gerente Centro'));
      conferAll();
      controller.startPayment();
      controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
      await controller.finish();
      final sale = database.nextOutboxBatch().lastWhere((item) => item.kind == 'sale').payload;
      expect([sale['quote_id'], sale['seller_id'], sale['customer_id']], [quoteId, clerkId, customerId]);
      expect((sale['items'] as List).map((item) => [(item as Map)['seller_id'], item['quote_id']]).toList(), [
        [clerkId, quoteId],
        [supervisorId, secondQuote],
      ]);
    });

    test('um orçamento só: o vendedor do item é o do orçamento, sem repetir na tela', () async {
      await ready();
      api.quoteResponse['O1-000004'] = quoteData(items: simple);
      expect(await controller.loadQuote('O1-000004'), isTrue);
      expect(controller.cart.lines.single.sellerId, clerkId);
      expect(controller.cart.lines.single.warnings.where((w) => w.startsWith('Vendedor')), isEmpty);
    });

    test('produto do orçamento lido no caixa confere o item (não soma nem cria outro item)', () async {
      await ready();
      api.quoteResponse['O1-000004'] = quoteData(items: simple);
      expect(await controller.loadQuote('O1-000004'), isTrue);
      controller.scan('7890000000017');
      expect(controller.cart.lines.map((line) => [line.quantityMilli, line.quoteId, line.checkedMilli]).toList(), [[2000, quoteId, 1000]]);
    });

    test('liberação feita no orçamento vale no caixa: não pede de novo', () async {
      await ready();
      api.quoteResponse['O1-000004'] = quoteData(items: [
        {'line': 1, 'product_id': soro, 'quantity': 1, 'unit_price': 5, 'discount': 0, 'total': 5, 'release': null,
         'zero_stock_release': {'supervisor_id': supervisorId, 'stock': 0}},
      ]);
      expect(await controller.loadQuote('O1-000004'), isTrue);
      final line = controller.cart.lines.single;
      expect([line.needsStockRelease, line.zeroStockRelease?.supervisorId, line.zeroStockRelease?.stockMilli], [false, supervisorId, 0]);
      expect(controller.linesNeedingStockRelease, isEmpty);
      conferAll();
      controller.startPayment();
      expect(controller.paying, isTrue);
    });

    test('quem tem a permissão puxa o orçamento e libera na hora', () async {
      await controller.login('2', '2468');
      controller.openShift(0);
      api.quoteResponse['O1-000004'] = quoteData(items: [
        {'line': 1, 'product_id': soro, 'quantity': 1, 'unit_price': 5, 'discount': 0, 'total': 5, 'release': null},
      ]);
      expect(await controller.loadQuote('O1-000004'), isTrue);
      expect(controller.cart.lines.single.zeroStockRelease?.supervisorId, supervisorId);
      expect(controller.linesNeedingStockRelease, isEmpty);
    });

    test('autoatendimento: o estoque negativo pede sempre o código e o PIN, mesmo de quem abriu o turno', () async {
      database.close();
      database = seeded(profile: 'self_service');
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
      );
      await controller.login('2', '2468');
      controller.openShift(0);
      await controller.identifySeller('2');
      controller.scan('7890000000024');
      expect(controller.cart.isEmpty, isTrue);
      expect(controller.pendingZeroStock, isNotNull);
      await controller.approveZeroStock('2', '2468');
      expect(controller.cart.lines.single.zeroStockRelease?.supervisorId, supervisorId);
    });

    test('orçamento: sem a permissão, o vendedor chama quem libera; a liberação vai no orçamento com o saldo', () async {
      database.close();
      database = seeded(profile: 'quote');
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
      );
      await controller.identifySeller('6');
      controller.scan('7890000000024');
      expect(controller.pendingZeroStock, isNotNull);
      await controller.approveZeroStock('6', '2468');
      expect(noticeCode(), 'FA981');
      await controller.approveZeroStock('2', '2468');
      final line = controller.cart.lines.single;
      expect(line.zeroStockRelease?.supervisorId, supervisorId);
      expect(await controller.finishQuote(printCoupon: false), isTrue);
      final quote = database.nextOutboxBatch().where((item) => item.kind == 'quote').last.payload;
      expect((quote['items'] as List).single, containsPair('zero_stock_release', {'supervisor_id': supervisorId, 'stock': 0.0}));
    });

    test('orçamento: quantidade além do estoque espera a liberação; sem ela, não conclui', () async {
      database.close();
      database = seeded(profile: 'quote');
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => now,
      );
      await controller.identifySeller('6');
      controller.scan('7890000000017');
      controller.setQuantity(controller.cart.lines.single, 50000);
      expect(await controller.finishQuote(printCoupon: false), isFalse);
      expect(noticeCode(), 'FA760');
      expect(await controller.releasePendingStock('2', '2468'), isTrue);
      expect(await controller.finishQuote(printCoupon: false), isTrue);
    });

    testWidgets('tela do orçamento: o item sem estoque mostra o painel de liberação; o cliente tem o histórico', (tester) async {
      database.close();
      database = seeded(profile: 'quote');
      api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735'};
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => now),
        printer: () => printer,
        terminalNumber: () => 1,
        customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
        clock: () => now,
      );
      await tester.runAsync(() => controller.identifySeller('6'));
      await tester.runAsync(() => controller.selectCustomer(customerId));
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      expect(find.byKey(const Key('customer-history-open')), findsOneWidget);
      controller.scan('7890000000024');
      await tester.pump();
      expect(find.byKey(const Key('zero-stock-panel')), findsOneWidget);
      await tester.runAsync(() => controller.approveZeroStock('2', '2468'));
      await tester.pump();
      expect(find.byKey(const Key('zero-stock-panel')), findsNothing);
      expect(controller.cart.lines.single.zeroStockRelease?.supervisorId, supervisorId);
    });

    testWidgets('tela: marca dois orçamentos e junta; o que espera liberação tem o botão', (tester) async {
      await tester.runAsync(ready);
      await tester.runAsync(() => controller.identifySeller('3'));
      api.openQuoteList = [
        {'id': quoteId, 'code': 'O1-000004', 'card_number': 15, 'seller_name': 'Balconista Ana', 'customer_name': null, 'total': 20, 'item_count': 1,
         'quoted_at': '2026-11-24T12:00:00Z', 'expires_at': '2026-11-25T03:00:00Z'},
        {'id': secondQuote, 'code': 'O1-000005', 'card_number': 16, 'seller_name': 'Gerente Centro', 'customer_name': null, 'total': 10,
         'item_count': 1, 'quoted_at': '2026-11-24T12:10:00Z', 'expires_at': '2026-11-25T03:00:00Z'},
      ];
      api.quoteResponse['O1-000004'] = quoteData(items: [
        {'line': 1, 'product_id': soro, 'quantity': 1, 'unit_price': 5, 'discount': 0, 'total': 5, 'release': null},
      ]);
      api.quoteResponse['O1-000005'] = second(customer: null);
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.tap(find.byKey(const Key('scan-field')));
      await tester.sendKeyEvent(LogicalKeyboardKey.f3);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('quote-merge'))).onPressed, isNull);
      await tester.tap(find.byKey(const Key('quote-pick-O1-000004')));
      await tester.tap(find.byKey(const Key('quote-pick-O1-000005')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('quote-merge')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('quote-lookup')), findsNothing);
      expect(controller.cart.lines, hasLength(2));
      // O soro veio sem estoque e sem liberação: o botão aparece; o gerente libera.
      expect(find.byKey(const Key('stock-release-open')), findsOneWidget);
      await tester.tap(find.byKey(const Key('stock-release-open')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('release-code')), '2');
      await tester.enterText(find.byKey(const Key('release-pin')), '2468');
      await tester.tap(find.byKey(const Key('release-confirm')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('stock-release-open')), findsNothing);
      expect(controller.linesNeedingStockRelease, isEmpty);
    });
  });

  testWidgets('parte D: o cartão do cliente mostra a curva ABC da filial, no caixa e no orçamento', (tester) async {
    await tester.runAsync(ready);
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    // Sem curva na filial: o cartão não mostra curva.
    api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'abc_curve': null};
    await tester.runAsync(() => controller.selectCustomer(customerId));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    expect(findTextContaining('Curva '), findsNothing);
    api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'abc_curve': 'A'};
    await tester.runAsync(() => controller.selectCustomer(customerId));
    expect(controller.cart.customer?.abcCurve, 'A');
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    api.customerData[customerId] = {
      'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração Com Um Nome Muito Comprido Para Caber Numa Linha', 'document': '11144477735',
      'abc_curve': 'A', 'agreements': [{'id': 'c1', 'name': 'Convênio dos Funcionários da Prefeitura Municipal'}],
    };
    await tester.runAsync(() => controller.selectCustomer(customerId));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    expect(findTextContaining('Curva A'), findsOneWidget);
    // Bloco do cliente: código, curva e documento juntos numa linha; convênio abreviado; tudo numa linha só.
    final facts = tester.widget<caps_ui.Text>(find.byKey(const Key('customer-facts')));
    expect(facts.maxLines, 1);
    expect(findTextContaining('CÓD. 7 · CURVA A · '), findsOneWidget);
    final agreements = tester.widget<caps_ui.Text>(find.byKey(const Key('customer-agreements')));
    expect([agreements.maxLines, agreements.overflow], [1, TextOverflow.ellipsis]);
    expect(findTextContaining('CONV.: CONVÊNIO DOS FUNCIONÁRIOS'), findsOneWidget);
    expect(tester.getSize(find.byKey(const Key('customer-name'))).height, lessThan(160));

    database.close();
    database = seeded(profile: 'quote');
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
      clock: () => now,
    );
    api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'abc_curve': 'B'};
    await tester.runAsync(() => controller.identifySeller('6'));
    await tester.runAsync(() => controller.selectCustomer(customerId));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    expect(findTextContaining('Curva B'), findsOneWidget);
    // Sem curva na filial: não mostra.
    api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'abc_curve': null};
    await tester.runAsync(() => controller.selectCustomer(customerId));
    await tester.pump();
    expect(findTextContaining('Curva '), findsNothing);
  });
}
