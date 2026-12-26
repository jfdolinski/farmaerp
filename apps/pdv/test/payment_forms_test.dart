import 'dart:convert';

import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/cart_snapshot.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Formas de pagamento cadastradas na retaguarda: descem para o caixa, aparecem no pagamento na ordem
// definida, preenchem a bandeira fixa, pedem a autorização quando marcado e sobem com a venda.
const cash = '019a0000-0000-7000-8000-0000000000a1';
const visa = '019a0000-0000-7000-8000-0000000000a2';
const pixPos = '019a0000-0000-7000-8000-0000000000a3';
const storeCredit = '019a0000-0000-7000-8000-0000000000a4';
const unknown = '019a0000-0000-7000-8000-0000000000a5';

PullItem form(
  String id,
  String name,
  String kind,
  int position, {
  String? brand,
  bool asks = false,
  bool checkCoupon = false,
  String? receiptPrint,
}) => PullItem(
  type: 'payment_form',
  id: id,
  data: {
    'name': name, 'kind': kind, 'card_brand': brand, 'asks_authorization': asks, 'position': position,
    if (checkCoupon) 'auto_print_check_coupon': true,
    'receipt_print': ?receiptPrint,
  },
);

void main() {
  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  test('cópia local: na ordem do caixa; inativa (vazia) sai; tipo desconhecido não aparece no caixa', () {
    final database = base.seeded();
    addTearDown(database.close);
    expect(database.paymentForms, isEmpty);
    database.applyPage(
      PullPage(format: 3, until: '12', items: [
        form(visa, 'Crédito Visa', 'credit_card', 20, brand: 'Visa'),
        form(cash, 'Dinheiro', 'cash', 10),
        form(pixPos, 'PIX maquininha', 'pix', 20, asks: true),
        form(unknown, 'Boleto', 'boleto', 90),
      ]),
      now: base.synced,
    );
    expect(database.paymentForms.map((f) => f.name).toList(), ['Dinheiro', 'Crédito Visa', 'PIX maquininha', 'Boleto']);
    expect(database.paymentForms[1].cardBrand, 'Visa');
    expect(database.paymentForms[2].asksAuthorization, isTrue);
    final controller = PosController(database: database, auth: PosAuth(database: database), printer: FakePrinter.new, terminalNumber: () => 1);
    expect(controller.paymentForms.map((f) => f.name).toList(), ['Dinheiro', 'Crédito Visa', 'PIX maquininha']);
    database.applyPage(PullPage(format: 3, until: '13', items: [const PullItem(type: 'payment_form', id: visa)]), now: base.synced);
    expect(database.paymentForms.map((f) => f.name).toList(), ['Dinheiro', 'PIX maquininha', 'Boleto']);
  });

  test('a venda guardada em andamento volta com a forma', () {
    final cart = Cart()..payments.add(Payment(method: PaymentMethod.creditCard, amountCents: 1000, formId: visa, formName: 'Crédito Visa'));
    final database = base.seeded();
    addTearDown(database.close);
    final restored = Cart();
    restoreCartSnapshot(jsonDecode(jsonEncode(cartSnapshot(cart, paying: true))) as Map<String, dynamic>, restored, database);
    expect([restored.payments.single.formId, restored.payments.single.label], [visa, 'Crédito Visa']);
    expect(Payment(method: PaymentMethod.pix, amountCents: 1).label, 'PIX');
  });

  group('no pagamento', () {
    late LocalDatabase database;
    late PosController controller;

    setUp(() {
      database = base.seeded();
      database.applyPage(
        PullPage(format: 3, until: '12', items: [
          form(cash, 'Dinheiro', 'cash', 10),
          form(visa, 'Crédito Visa', 'credit_card', 20, brand: 'Visa'),
          form(pixPos, 'PIX maquininha', 'pix', 30, asks: true),
          form(storeCredit, 'Crediário', 'store_credit', 40),
        ]),
        now: base.synced,
      );
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
        printer: FakePrinter.new,
        terminalNumber: () => 1,
        clock: () => base.synced.add(const Duration(minutes: 5)),
      );
    });
    tearDown(() => database.close());

    Future<void> paying(WidgetTester tester) async {
      await tester.runAsync(() => controller.login('3', '2468'));
      controller.openShift(0);
      await tester.runAsync(() => controller.identifySeller('3'));
      controller.scan('7890000000017');
      controller.scan('7890000000017');
      controller.startPayment();
      await tester.binding.setSurfaceSize(const Size(1500, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pump();
    }

    Future<void> launch(WidgetTester tester, String amount) async {
      await tester.enterText(find.byKey(const Key('payment-amount')), amount);
      await tester.ensureVisible(find.byKey(const Key('add-payment')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('add-payment')));
      await tester.pump();
    }

    testWidgets('mostra as formas cadastradas na ordem; começa no dinheiro; sem conta, o crediário não aparece', (tester) async {
      await paying(tester);
      expect(find.byKey(const Key('form-$cash')), findsOneWidget);
      expect(find.byKey(const Key('form-$visa')), findsOneWidget);
      expect(find.byKey(const Key('form-$storeCredit')), findsNothing);
      expect(find.byKey(const Key('method-cash')), findsNothing);
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$cash'))).selected, isTrue);
      final xs = [cash, visa, pixPos].map((id) => tester.getTopLeft(find.byKey(Key('form-$id'))).dx).toList();
      expect(xs, orderedEquals([...xs]..sort()));
      expect(findText('Crédito Visa'), findsOneWidget);
    });

    // Hábitos da pessoa calculados na central: a ordem de uso das formas nos últimos 30 dias.
    void habits(Object? habits) {
      final item = base.user(base.operatorId, 3, 'Operador Centro', const ['sales.sell', 'sales.quote'], const {'sale_discount': 5});
      database.applyPage(
        PullPage(format: 3, until: '14', items: [PullItem(type: 'user', id: item.id, data: {...item.data!, 'habits': habits})]),
        now: base.synced,
      );
    }

    testWidgets('com uso: formas na ordem de quem está no caixa, a mais usada já marcada; as não usadas depois, na ordem da retaguarda', (tester) async {
      habits({'payment_order': [pixPos, visa, unknown], 'discount_mode': 'final_price'});
      expect(database.userById(base.operatorId)?.paymentOrder, [pixPos, visa, unknown]);
      expect(database.userById(base.operatorId)?.discountMode, 'final_price');
      await paying(tester);
      expect(controller.paymentForms.map((f) => f.id).toList(), [pixPos, visa, cash, storeCredit]);
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$pixPos'))).selected, isTrue);
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$cash'))).selected, isFalse);
      final xs = [pixPos, visa, cash].map((id) => tester.getTopLeft(find.byKey(Key('form-$id'))).dx).toList();
      expect(xs, orderedEquals([...xs]..sort()));
    });

    testWidgets('sem uso (lista vazia ou hábito fora do formato): ordem da retaguarda e começa no dinheiro', (tester) async {
      habits({'payment_order': 'x', 'discount_mode': 'outro'});
      expect(database.userById(base.operatorId)?.paymentOrder, isEmpty);
      expect(database.userById(base.operatorId)?.discountMode, isNull);
      habits({'payment_order': const [], 'discount_mode': null});
      await paying(tester);
      expect(controller.paymentForms.map((f) => f.id).toList(), [cash, visa, pixPos, storeCredit]);
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$cash'))).selected, isTrue);
    });

    SaleCustomer withDefault(String formId, {String status = 'active', num limit = 100}) => SaleCustomer.fromData('019a0000-0000-7000-8000-0000000000c1', {
      'name': 'Cliente', 'code': 9, 'default_payment_form_id': formId,
      'credit': {
        'account_id': '019a0000-0000-7000-8000-0000000000c2', 'status': status, 'credit_limit': limit,
        'terms': {'due_mode': 'closing', 'closing_day': 25, 'due_day': 10, 'interval_days': 30, 'own': false},
        'policy': {'late_fee_percent': 2, 'monthly_interest_percent': 1, 'max_installments': 3, 'block_after_days': 30},
        'installments': const [], 'dependents': const [],
      },
    });
    bool selected(WidgetTester tester, String id) => tester.widget<ChoiceChip>(find.byKey(Key('form-$id'))).selected;

    testWidgets('a forma padrão do cliente vem marcada, na frente da mais usada pela pessoa', (tester) async {
      habits({'payment_order': [pixPos, visa]});
      controller.cart.customer = withDefault(storeCredit);
      await paying(tester);
      expect(selected(tester, storeCredit), isTrue);
    });

    testWidgets('crediário bloqueado ou sem limite: vale a regra de sempre', (tester) async {
      habits({'payment_order': [pixPos, visa]});
      controller.cart.customer = withDefault(storeCredit, status: 'blocked');
      await paying(tester);
      expect(selected(tester, pixPos), isTrue);
    });

    testWidgets('sem limite livre no crediário, começa na mais usada', (tester) async {
      habits({'payment_order': [pixPos, visa]});
      controller.cart.customer = withDefault(storeCredit, limit: 0);
      await paying(tester);
      expect(selected(tester, pixPos), isTrue);
    });

    testWidgets('cliente identificado com o pagamento aberto: a forma padrão entra uma vez, e a troca à mão fica', (tester) async {
      await paying(tester);
      expect(selected(tester, cash), isTrue);
      controller.cart.customer = withDefault(visa);
      controller.clearNotice();
      await tester.pump();
      expect(selected(tester, visa), isTrue);
      await tester.tap(find.byKey(const Key('form-$cash')));
      await tester.pump();
      controller.clearNotice();
      await tester.pump();
      expect(selected(tester, cash), isTrue);
    });

    testWidgets('trocado por um cliente sem forma padrão, volta para a regra de sempre', (tester) async {
      controller.cart.customer = withDefault(visa);
      await paying(tester);
      expect(selected(tester, visa), isTrue);
      controller.cart.customer = const SaleCustomer(id: '019a0000-0000-7000-8000-0000000000c9', name: 'Outra pessoa', code: 10);
      controller.clearNotice();
      await tester.pump();
      expect(selected(tester, cash), isTrue);
    });

    testWidgets('a forma mais usada que não vale para esta venda (crediário sem conta) cede para a próxima', (tester) async {
      habits({'payment_order': [storeCredit, visa]});
      await paying(tester);
      expect(find.byKey(const Key('form-$storeCredit')), findsNothing);
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$visa'))).selected, isTrue);
    });

    testWidgets('sem forma de dinheiro, começa na primeira que vale para a venda (crediário sem conta não)', (tester) async {
      database.applyPage(
        PullPage(format: 3, until: '13', items: [const PullItem(type: 'payment_form', id: cash), form(storeCredit, 'Crediário', 'store_credit', 5)]),
        now: base.synced,
      );
      await paying(tester);
      expect(find.byKey(const Key('form-$storeCredit')), findsNothing);
      expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$visa'))).selected, isTrue);
      expect(find.byKey(const Key('card-brand')), findsOneWidget);
    });

    testWidgets('cartão com bandeira fixa: já preenchida, não muda; a forma vai na venda', (tester) async {
      await paying(tester);
      await tester.tap(find.byKey(const Key('form-$visa')));
      await tester.pump();
      final brand = tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('card-brand')), matching: find.byType(EditableText)));
      expect([brand.controller.text, brand.readOnly], ['Visa', isTrue]);
      await launch(tester, '5,00');
      final payment = controller.cart.payments.single;
      expect([payment.method, payment.formId, payment.formName, payment.cardBrand], [PaymentMethod.creditCard, visa, 'Crédito Visa', 'Visa']);
      expect(findText('Crédito Visa'), findsWidgets);
      // A bandeira continua preenchida para o próximo pagamento na mesma forma.
      expect(tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('card-brand')), matching: find.byType(EditableText))).controller.text, 'Visa');
    });

    testWidgets('PIX que pede autorização: sem o código não lança; com o código lança e finaliza; sobe com a forma', (tester) async {
      await paying(tester);
      await tester.tap(find.byKey(const Key('form-$pixPos')));
      await tester.pump();
      expect(find.byKey(const Key('card-brand')), findsNothing);
      expect(find.byKey(const Key('authorization')), findsOneWidget);
      await launch(tester, '20,00');
      expect(controller.cart.payments, isEmpty);
      expect(findTextContaining('código de autorização'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('authorization')), 'ABC123');
      await launch(tester, '20,00');
      for (var i = 0; i < 5 && controller.lastSale == null; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      // Quitou: a venda foi finalizada e subiu com a forma e a autorização.
      expect(controller.lastSale, isNotNull);
      final sale = database.nextOutboxBatch().where((item) => item.kind == 'sale').single.payload;
      final payment = (sale['payments'] as List).single as Map;
      expect([payment['method'], payment['payment_form_id'], payment['authorization_code']], ['pix', pixPos, 'ABC123']);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    });
  });

  // Forma com o cupom de conferência automático: ao finalizar a venda paga com ela, o caixa imprime
  // também o cupom de conferência (montado aqui, a venda ainda não subiu).
  group('cupom de conferência automático', () {
    const debit = '019a0000-0000-7000-8000-0000000000a6';
    late LocalDatabase database;
    late PosController controller;
    late FakePrinter printer;

    setUp(() async {
      database = base.seeded();
      database.applyPage(
        PullPage(format: 3, until: '12', items: [
          form(cash, 'Dinheiro', 'cash', 10),
          form(debit, 'Débito conferido', 'debit_card', 20, checkCoupon: true),
        ]),
        now: base.synced,
      );
      printer = FakePrinter();
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => base.synced.add(const Duration(minutes: 5)),
      );
      await controller.login('3', '2468');
      controller.openShift(0);
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      controller.scan('7890000000017');
      controller.skipInvoiceDocument();
    });
    tearDown(() => database.close());

    test('a cópia local guarda a opção (desligada quando não vem)', () {
      expect({for (final f in database.paymentForms) f.name: f.autoPrintCheckCoupon}, {'Dinheiro': false, 'Débito conferido': true});
    });

    test('paga com a forma marcada: imprime o comprovante e o cupom de conferência; a reimpressão não repete o cupom', () async {
      controller.addPayment(Payment(method: PaymentMethod.debitCard, amountCents: controller.cart.totalCents, formId: debit, formName: 'Débito conferido'));
      await controller.finish();
      final code = controller.lastSale!.code;
      expect(printer.printed.keys, containsAll([code, '$code-conferencia']));
      final check = printer.printed['$code-conferencia']!;
      final texts = receiptTexts(check);
      expect(texts, containsAll(['CUPOM DE CONFERÊNCIA', 'Não é documento fiscal']));
      expect(texts, contains(startsWith('Venda $code')));
      // O vendedor e o produto com a quantidade (2 unidades): os códigos que a venda nova lê.
      final barcodes = [for (final line in check) if (line.barcode) line.text];
      expect(barcodes, contains('V3'));
      expect(barcodes, contains('2*7890000000017'));
      printer.printed.clear();
      await controller.reprint();
      expect(printer.printed.keys, [code]);
    });

    test('comprovante com falha na impressora: o cupom de conferência sai assim mesmo, com o aviso', () async {
      controller.addPayment(Payment(method: PaymentMethod.debitCard, amountCents: controller.cart.totalCents, formId: debit, formName: 'Débito conferido'));
      printer
        ..failure = StateError('sem papel')
        ..failOnly = '1-000001';
      await controller.finish();
      final code = controller.lastSale!.code;
      expect(code, printer.failOnly);
      expect(printer.printed.keys, ['$code-conferencia']);
      expect(controller.notice?.reference, contains('FA973'));
    });

    test('paga com outra forma (ou sem forma cadastrada): só o comprovante', () async {
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.totalCents, formId: cash, formName: 'Dinheiro'));
      await controller.finish();
      expect(printer.printed.keys, [controller.lastSale!.code]);
    });
  });

  // Impressão do cupom pela forma de pagamento: automática (o padrão), perguntar ou não imprimir.
  // Com mais de uma forma na venda vale a mais forte: automática, depois perguntar.
  group('impressão do cupom pela forma', () {
    const ask = '019a0000-0000-7000-8000-0000000000b1';
    const silent = '019a0000-0000-7000-8000-0000000000b2';
    late LocalDatabase database;
    late PosController controller;
    late FakePrinter printer;

    setUp(() {
      database = base.seeded();
      database.applyPage(
        PullPage(format: 3, until: '12', items: [
          form(cash, 'Dinheiro', 'cash', 10),
          form(ask, 'Débito pergunta', 'debit_card', 20, receiptPrint: 'ask'),
          form(silent, 'Crédito sem cupom', 'credit_card', 30, receiptPrint: 'none', checkCoupon: true),
          form(pixPos, 'PIX', 'pix', 40, receiptPrint: 'outra'),
        ]),
        now: base.synced,
      );
      printer = FakePrinter();
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => base.synced.add(const Duration(minutes: 5)),
      );
    });
    tearDown(() => database.close());

    Future<void> sale() async {
      await controller.login('3', '2468');
      controller.openShift(0);
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      controller.scan('7890000000017');
      controller.skipInvoiceDocument();
    }

    Payment pay(String formId, PaymentMethod method, int cents) => Payment(method: method, amountCents: cents, formId: formId, formName: 'Forma');

    test('a cópia local guarda a opção; sem o campo ou com valor desconhecido é automática', () {
      expect({for (final f in database.paymentForms) f.name: f.receiptPrint}, {
        'Dinheiro': ReceiptPrintMode.automatic,
        'Débito pergunta': ReceiptPrintMode.ask,
        'Crédito sem cupom': ReceiptPrintMode.none,
        'PIX': ReceiptPrintMode.automatic,
      });
    });

    test('não imprimir: só o cupom de conferência da forma marcada sai; a reimpressão continua valendo', () async {
      await sale();
      controller.addPayment(pay(silent, PaymentMethod.creditCard, controller.cart.totalCents));
      await controller.finish();
      final code = controller.lastSale!.code;
      expect(printer.printed.keys, ['$code-conferencia']);
      expect(controller.asksReceiptPrint, isFalse);
      printer.printed.clear();
      await controller.reprint();
      expect(printer.printed.keys, [code]);
    });

    test('perguntar: nada sai até a resposta; "sim" imprime, "não" segue sem imprimir', () async {
      await sale();
      controller.addPayment(pay(ask, PaymentMethod.debitCard, controller.cart.totalCents));
      await controller.finish();
      final code = controller.lastSale!.code;
      expect(printer.printed, isEmpty);
      expect([controller.asksReceiptPrint, controller.receiptAskSaleCode], [isTrue, code]);
      await controller.answerReceiptPrint(true);
      expect(printer.printed.keys, [code]);
      expect(controller.asksReceiptPrint, isFalse);
      // Responder de novo não repete a impressão.
      printer.printed.clear();
      await controller.answerReceiptPrint(true);
      expect(printer.printed, isEmpty);

      await controller.identifySeller('3');
      controller.scan('7890000000017');
      controller.skipInvoiceDocument();
      controller.addPayment(pay(ask, PaymentMethod.debitCard, controller.cart.totalCents));
      await controller.finish();
      expect(controller.asksReceiptPrint, isTrue);
      await controller.answerReceiptPrint(false);
      expect(printer.printed, isEmpty);
      expect(controller.asksReceiptPrint, isFalse);
    });

    test('mais de uma forma: com uma automática imprime; perguntar passa na frente de não imprimir', () async {
      await sale();
      final total = controller.cart.totalCents;
      controller.addPayment(pay(silent, PaymentMethod.creditCard, 100));
      controller.addPayment(pay(ask, PaymentMethod.debitCard, 100));
      controller.addPayment(pay(cash, PaymentMethod.cash, total - 200));
      await controller.finish();
      expect(controller.asksReceiptPrint, isFalse);
      // A forma "sem cupom" pede o de conferência: ele acompanha o cupom da venda.
      final code = controller.lastSale!.code;
      expect(printer.printed.keys, containsAll([code, '$code-conferencia']));

      printer.printed.clear();
      await controller.identifySeller('3');
      controller.scan('7890000000017');
      controller.skipInvoiceDocument();
      controller.addPayment(pay(silent, PaymentMethod.creditCard, 100));
      controller.addPayment(pay(ask, PaymentMethod.debitCard, controller.cart.totalCents - 100));
      await controller.finish();
      // O de conferência sai sem esperar a resposta, e o "sim" não o repete.
      final asked = controller.lastSale!.code;
      expect(printer.printed.keys, ['$asked-conferencia']);
      expect(controller.asksReceiptPrint, isTrue);
      printer.printed.clear();
      await controller.answerReceiptPrint(true);
      expect(printer.printed.keys, [asked]);
    });

    test('pagamento sem forma cadastrada imprime, como sempre', () async {
      await sale();
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.totalCents));
      await controller.finish();
      expect(printer.printed.keys, [controller.lastSale!.code]);
    });

    testWidgets('perguntar: a tela abre "Imprimir o cupom?" e o Sim imprime', (tester) async {
      await tester.runAsync(sale);
      await tester.binding.setSurfaceSize(const Size(1500, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pump();
      controller.addPayment(pay(ask, PaymentMethod.debitCard, controller.cart.totalCents));
      await tester.runAsync(controller.finish);
      for (var i = 0; i < 5 && find.byKey(const Key('receipt-print-ask')).evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byKey(const Key('receipt-print-ask')), findsOneWidget);
      expect(printer.printed, isEmpty);
      await tester.tap(find.byKey(const Key('receipt-print-yes')));
      for (var i = 0; i < 5 && printer.printed.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      // A janela termina de fechar.
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const Key('receipt-print-ask')), findsNothing);
      expect(printer.printed.keys, [controller.lastSale!.code]);
      expect(controller.asksReceiptPrint, isFalse);
    });
  });
}
