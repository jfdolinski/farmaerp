import 'dart:convert';

import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/cart_snapshot.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/split_bill.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Dividir a conta: partes iguais (os centavos que sobram na primeira), uma pessoa de cada vez no
// pagamento, cada uma na forma que quiser. Continua uma venda e uma nota só; no comprovante, cada
// pagamento sai como "Parte x de N".
const cash = '019a0000-0000-7000-8000-0000000000a1';
const visa = '019a0000-0000-7000-8000-0000000000a2';

PullItem form(String id, String name, String kind, int position, {String? brand}) => PullItem(
  type: 'payment_form',
  id: id,
  data: {'name': name, 'kind': kind, 'card_brand': brand, 'asks_authorization': false, 'position': position},
);

void main() {
  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  test('partes iguais: os centavos que sobram vão na primeira', () {
    expect(splitShares(10000, 3), [3334, 3333, 3333]);
    expect(splitShares(2000, 3), [668, 666, 666]);
    expect(splitShares(1000, 2), [500, 500]);
    expect(splitShares(2000, 3).fold(0, (sum, part) => sum + part), 2000);
  });

  late LocalDatabase database;
  late PosController controller;
  late FakePrinter printer;

  setUp(() {
    database = base.seeded();
    database.applyPage(
      PullPage(format: 3, until: '12', items: [
        form(cash, 'Dinheiro', 'cash', 10),
        form(visa, 'Crédito Visa', 'credit_card', 20, brand: 'Visa'),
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

  // Venda de R$ 20,00 (2 dipironas de R$ 10,00).
  Future<void> sale() async {
    await controller.login('3', '2468');
    controller.openShift(0);
    await controller.identifySeller('3');
    controller.scan('7890000000017');
    controller.scan('7890000000017');
    controller.skipInvoiceDocument();
  }

  Payment money(int cents) => Payment(method: PaymentMethod.cash, amountCents: cents, formId: cash, formName: 'Dinheiro');
  Payment card(int cents) => Payment(method: PaymentMethod.creditCard, amountCents: cents, formId: visa, formName: 'Crédito Visa', cardBrand: 'Visa');

  group('na venda', () {
    test('3 pessoas, formas diferentes: troco na hora para quem paga a parte no dinheiro; uma venda só, com "Parte x de 3"', () async {
      await sale();
      expect(controller.cart.totalCents, 2000);
      expect(controller.canSplit, isTrue);
      expect(controller.startSplit(1), isFalse);
      expect(controller.startSplit(21), isFalse);
      expect(controller.startSplit(3), isTrue);
      expect(controller.paying, isTrue);
      var turn = controller.splitTurn!;
      expect([turn.person, turn.of, turn.leftCents], [1, 3, 668]);
      expect(controller.splitLeftIfPaidWith(PaymentMethod.cash), 668);

      // Pessoa 1 entrega R$ 10,00 no dinheiro: lança só a parte e o troco dela sai na hora.
      controller.addPayment(money(1000));
      final first = controller.cart.payments.single;
      expect([first.amountCents, first.receivedCents, first.splitChangeCents, first.splitPart, first.splitOf], [668, 1000, 332, 1, 3]);
      expect(controller.cart.changeCents, 0);
      turn = controller.splitTurn!;
      expect([turn.person, turn.leftCents], [2, 666]);

      // Pessoa 2 no cartão.
      controller.addPayment(card(666));
      turn = controller.splitTurn!;
      expect([turn.person, turn.leftCents, turn.last], [3, 666, isTrue]);

      // Pessoa 3 (a última) entrega R$ 10,00: o troco dela é o troco da venda.
      controller.addPayment(money(1000));
      expect(controller.cart.payments.last.amountCents, 1000);
      expect(controller.cart.changeCents, 334);
      await controller.finish();
      expect(controller.lastSale!.changeCents, 334);

      final payload = database.nextOutboxBatch().where((item) => item.kind == 'sale').single.payload;
      final payments = (payload['payments'] as List).cast<Map>();
      expect([for (final p in payments) [p['method'], p['amount'], p['change'], p['split_part'], p['split_of']]], [
        ['cash', 6.68, 0, 1, 3],
        ['credit_card', 6.66, 0, 2, 3],
        ['cash', 10, 3.34, 3, 3],
      ]);

      final texts = receiptTexts(printer.printed[controller.lastSale!.code]!);
      expect(texts, contains(allOf(startsWith('Parte 1 de 3 · Dinheiro'), endsWith('R\$ 6,68'))));
      expect(texts, contains('  Recebido R\$ 10,00 · troco R\$ 3,32'));
      expect(texts, contains(allOf(startsWith('Parte 2 de 3 · Crédito Visa'), endsWith('R\$ 6,66'))));
      expect(texts, contains(allOf(startsWith('Parte 3 de 3 · Dinheiro'), endsWith('R\$ 10,00'))));
      // A 2ª via da última venda sai igual.
      printer.printed.clear();
      await controller.reprint();
      expect(receiptTexts(printer.printed.values.single), contains(startsWith('Parte 2 de 3 · Crédito Visa')));
    });

    test('pagamento a menos fica na mesma pessoa; tirar o pagamento volta a vez', () async {
      await sale();
      controller.startSplit(2);
      controller.addPayment(card(400));
      expect([controller.splitTurn!.person, controller.splitTurn!.leftCents], [1, 600]);
      controller.addPayment(money(600));
      expect([controller.splitTurn!.person, controller.splitTurn!.leftCents], [2, 1000]);
      controller.removePayment(controller.cart.payments.last);
      expect([controller.splitTurn!.person, controller.splitTurn!.leftCents], [1, 600]);
    });

    test('cancelar no meio: o que foi pago fica como pagamento normal e o saldo segue como sempre', () async {
      await sale();
      controller.startSplit(3);
      controller.addPayment(money(668));
      controller.cancelSplit();
      expect(controller.splitTurn, isNull);
      expect(controller.cart.splitCount, isNull);
      final paid = controller.cart.payments.single;
      expect([paid.amountCents, paid.splitPart, paid.splitOf], [668, null, null]);
      expect(controller.cart.remainingCents, 1332);
      controller.addPayment(card(1332));
      await controller.finish();
      final payload = database.nextOutboxBatch().where((item) => item.kind == 'sale').single.payload;
      expect([for (final p in (payload['payments'] as List).cast<Map>()) p.containsKey('split_part')], [false, false]);
      expect(receiptTexts(printer.printed[controller.lastSale!.code]!).where((text) => text.startsWith('Parte')), isEmpty);
    });

    test('total mudou no meio (item a mais): quem pagou continua pago e as partes que faltam se refazem sobre o saldo', () async {
      await sale();
      controller.startSplit(3);
      controller.addPayment(money(668));
      controller.backToItems();
      expect(controller.cart.payments, hasLength(1));
      controller.scan('7890000000017');
      expect(controller.cart.totalCents, 3000);
      expect(controller.cart.payments.single.amountCents, 668);
      controller.startPayment();
      final turn = controller.splitTurn!;
      // Saldo de R$ 23,32 entre as 2 pessoas que faltam.
      expect([turn.person, turn.leftCents], [2, 1166]);
      controller.addPayment(card(1166));
      expect([controller.splitTurn!.person, controller.splitTurn!.leftCents], [3, 1166]);
    });

    test('total baixou no meio (item a menos): as partes que faltam se refazem sobre o saldo menor', () async {
      await sale();
      controller.startSplit(3);
      controller.addPayment(card(668));
      controller.backToItems();
      controller.setQuantity(controller.cart.lines.single, 1000);
      expect(controller.cart.totalCents, 1000);
      controller.startPayment();
      // Saldo de R$ 3,32 entre as 2 pessoas que faltam.
      expect([controller.splitTurn!.person, controller.splitTurn!.leftCents], [2, 166]);
      controller.addPayment(money(166));
      controller.addPayment(money(166));
      expect(controller.cart.remainingCents, 0);
      expect(controller.splitTurn, isNull);
    });

    test('todas pagas e o total subiu depois: a diferença fica com a última pessoa', () async {
      await sale();
      controller.startSplit(2);
      controller.addPayment(card(1000));
      controller.addPayment(card(1000));
      expect(controller.splitTurn, isNull);
      controller.backToItems();
      controller.scan('7890000000017');
      controller.startPayment();
      final turn = controller.splitTurn!;
      expect([turn.person, turn.leftCents, turn.last], [2, 1000, isTrue]);
      controller.addPayment(money(1000));
      expect(controller.cart.payments.last.splitPart, 2);
    });

    test('tirar um pagamento de quem já tinha completado a parte reabre a parte dela', () async {
      await sale();
      controller.startSplit(3);
      controller.addPayment(card(300));
      controller.addPayment(money(368));
      expect(controller.splitTurn!.person, 2);
      controller.removePayment(controller.cart.payments.first);
      expect([controller.splitTurn!.person, controller.splitTurn!.leftCents], [1, 300]);
    });

    test('sem divisão, voltar aos itens limpa os pagamentos como sempre', () async {
      await sale();
      controller.startPayment();
      controller.addPayment(money(500));
      controller.backToItems();
      expect(controller.cart.payments, isEmpty);
    });

    test('a venda guardada em andamento volta com a divisão e de quem é cada pagamento', () async {
      await sale();
      controller.startSplit(3);
      controller.addPayment(money(1000));
      final restored = Cart();
      restoreCartSnapshot(
        jsonDecode(jsonEncode(cartSnapshot(controller.cart, paying: true))) as Map<String, dynamic>,
        restored,
        database,
      );
      final payment = restored.payments.single;
      expect([restored.splitCount, payment.splitPart, payment.splitOf, payment.amountCents, payment.receivedCents], [3, 1, 3, 668, 1000]);
    });
  });

  testWidgets('no caixa: botão Dividir conta, em quantas pessoas, e o pagamento pessoa a pessoa', (tester) async {
    await tester.runAsync(() => controller.login('3', '2468'));
    controller.openShift(0);
    await tester.runAsync(() => controller.identifySeller('3'));
    controller.scan('7890000000017');
    controller.scan('7890000000017');
    controller.skipInvoiceDocument();
    await tester.binding.setSurfaceSize(const Size(1500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pump();

    expect(findText('Dividir conta (Ctrl+D)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('split-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('split-dialog')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('split-people')), '3');
    await tester.pump();
    expect(findText('Pessoa 1 paga R\$ 6,68 e as outras R\$ 6,66'), findsOneWidget);
    await tester.tap(find.byKey(const Key('split-confirm')));
    await tester.pumpAndSettle();

    String amount() => tester
        .widget<EditableText>(find.descendant(of: find.byKey(const Key('payment-amount')), matching: find.byType(EditableText)))
        .controller
        .text;
    Future<void> launch(String value) async {
      await tester.enterText(find.byKey(const Key('payment-amount')), value);
      await tester.ensureVisible(find.byKey(const Key('add-payment')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('add-payment')));
      await tester.pump();
    }

    expect(findText('Pessoa 1 de 3 — R\$ 6,68'), findsOneWidget);
    expect(amount(), '6,68');
    await launch('10,00');
    expect(findText('Troco da pessoa 1: R\$ 3,32'), findsOneWidget);
    expect(findText('Pessoa 2 de 3 — R\$ 6,66'), findsOneWidget);
    expect(amount(), '6,66');

    await tester.tap(find.byKey(const Key('form-$visa')));
    await tester.pump();
    await launch('6,66');
    expect(findText('Pessoa 3 de 3 — R\$ 6,66'), findsOneWidget);
    // A próxima pessoa começa de novo na forma de sempre (dinheiro).
    expect(tester.widget<ChoiceChip>(find.byKey(const Key('form-$cash'))).selected, isTrue);
    expect(amount(), '6,66');
    expect(findTextContaining('Parte 2 de 3 · Crédito Visa'), findsOneWidget);

    await launch('6,66');
    for (var i = 0; i < 5 && controller.lastSale == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    expect(controller.lastSale, isNotNull);
    expect(controller.cart.splitCount, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  });

  testWidgets('com o "CPF na nota?" ainda por perguntar: a janela da divisão fecha e a pergunta abre por cima do pagamento', (tester) async {
    await tester.runAsync(() => controller.login('3', '2468'));
    controller.openShift(0);
    await tester.runAsync(() => controller.identifySeller('3'));
    controller.scan('7890000000017');
    controller.scan('7890000000017');
    await tester.binding.setSurfaceSize(const Size(1500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('split-dialog')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('split-people')), '2');
    await tester.tap(find.byKey(const Key('split-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('split-dialog')), findsNothing);
    expect(find.byKey(const Key('invoice-document-none')), findsOneWidget);
    await tester.tap(find.byKey(const Key('invoice-document-none')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('invoice-document-none')), findsNothing);
    expect(controller.paying, isTrue);
    expect(findText('Pessoa 1 de 2 — R\$ 10,00'), findsOneWidget);
  });

  testWidgets('cancelar a divisão no pagamento: o valor volta a ser o que falta', (tester) async {
    await tester.runAsync(() => controller.login('3', '2468'));
    controller.openShift(0);
    await tester.runAsync(() => controller.identifySeller('3'));
    controller.scan('7890000000017');
    controller.scan('7890000000017');
    controller.skipInvoiceDocument();
    controller.startSplit(2);
    controller.addPayment(money(1000));
    await tester.binding.setSurfaceSize(const Size(1500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pump();
    expect(findText('Pessoa 2 de 2 — R\$ 10,00'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('split-cancel')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('split-cancel')));
    await tester.pump();
    expect(find.byKey(const Key('split-turn')), findsNothing);
    expect(findText('Falta: R\$ 10,00'), findsOneWidget);
    expect(findTextContaining('Parte 1 de 2'), findsNothing);
  });
}
