import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/credit.dart';
import 'package:farmaerp_pdv/pos/credit_edit_dialogs.dart';
import 'package:farmaerp_pdv/pos/credit_engine.dart';
import 'package:farmaerp_pdv/pos/credit_receipt.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/receipt.dart' show receiptBodyWidth;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'caps_finders.dart';
import 'pos_test.dart' show FakePrinter, hashFor;

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const managerId = '019a0000-0000-7000-8000-00000000000d';
const dipirona = '019a0000-0000-7000-8000-000000000027';
const customerId = '019a0000-0000-7000-8000-000000000032';
const dependentId = '019a0000-0000-7000-8000-000000000033';

// Venda em 24/11/2026 às 10h05 (horário de Brasília): fatura que fecha dia 25, vence 10/12.
final synced = DateTime.utc(2026, 11, 24, 13);
late String pin;

PullItem user(String id, int code, String name, Map<String, Object?> limits, {List<String> extra = const []}) => PullItem(type: 'user', id: id, data: {
  'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': ['sales.sell', 'sales.return', ...extra],
  'limits': limits, 'pin_hash': pin,
});

Map<String, Object?> credit({String status = 'active', List<Map<String, Object?>> installments = const []}) => {
  'account_id': '019a0000-0000-7000-8000-000000000040',
  'status': status,
  'credit_limit': 100,
  'terms': {'due_mode': 'closing', 'closing_day': 25, 'due_day': 10, 'interval_days': 30, 'own': false},
  'policy': {'late_fee_percent': 2, 'monthly_interest_percent': 1, 'max_installments': 3, 'block_after_days': 30},
  'installments': installments,
  'dependents': [
    {'id': dependentId, 'name': 'Filha', 'relationship': 'child'},
  ],
};

PullItem customer(Map<String, Object?>? creditData) => PullItem(type: 'customer', id: customerId, data: {
  'code': 1, 'person_type': 'individual', 'name': 'Cliente Demonstração', 'document': '11144477735', 'agreements': const [],
  'birth_date': '1980-11-30', 'phone': '41999998888', 'street': 'Rua das Flores', 'street_number': '100', 'district': 'Centro',
  'city': 'Curitiba', 'state': 'PR', 'abc_curve': 'A',
  'credit': creditData,
});

LocalDatabase seeded(Map<String, Object?>? creditData) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 5, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'return_days': 7,
        'fixed_seller_id': operatorId,
      }),
      user(operatorId, 3, 'Operador Centro', const {'cash_withdrawal': 1000, 'credit_sale': 50}),
      user(managerId, 2, 'Gerente Centro', const {'cash_withdrawal': 1000, 'credit_sale': 500},
          extra: const ['credit.change_due', 'credit.renegotiate', 'credit.debit']),
      PullItem(type: 'product', id: dipirona, data: {
        'code': 1, 'name': 'Dipirona 500 mg', 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': false,
        'barcodes': [
          {'id': '019a0000-0000-7001-8000-000000000027', 'code': '7890000000017', 'is_primary': true, 'fraction_quantity': null},
        ],
        'taxes': const [],
      }),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
      customer(creditData),
    ]),
    now: synced,
  );
  return database;
}

void main() {
  late FakeApi api;
  late LocalDatabase database;
  late FakePrinter printer;
  late DateTime now;
  late PosController controller;

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  PosController controllerFor(LocalDatabase db) => PosController(
    database: db,
    auth: PosAuth(database: db, clock: () => now),
    printer: () => printer,
    terminalNumber: () => 1,
    saleForReturn: (code) => api.saleForReturn(accessToken: 't', code: code),
    clock: () => now,
  );

  void start(Map<String, Object?>? creditData) {
    api = FakeApi();
    database = seeded(creditData);
    printer = FakePrinter();
    now = synced.add(const Duration(minutes: 5));
    controller = controllerFor(database);
  }

  tearDown(() => database.close());

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');

  void identify() {
    final row = database.customerById(customerId)!;
    controller.cart.customer = SaleCustomer(
      id: customerId,
      name: row['name']! as String,
      code: row['code']! as int,
      credit: CreditAccount.fromJson(row['credit']),
    );
  }

  Future<void> sellItems(int quantity) async {
    if (controller.operator == null) {
      await controller.login('3', '2468');
      controller.openShift(10000);
    }
    controller.scan('7890000000017');
    controller.setQuantity(controller.cart.lines.single, quantity * 1000);
    identify();
    controller.startPayment();
    // Sem CPF na nota: a pergunta do pagamento já respondida.
    controller.skipInvoiceDocument();
  }

  List<Map<String, Object?>> outbox(String kind) =>
      database.nextOutboxBatch().where((item) => item.kind == kind).map((item) => item.payload).toList();

  test('venda no crediário: parcelas, liberação acima do limite do operador, payload e comprovante', () async {
    start(credit());
    await sellItems(6);
    expect(controller.saleCredit!.availableCents, 10000);
    expect(controller.checkCreditPayment(6000, 4), isFalse);
    expect(noticeCode(), 'FA843');
    // R$ 60 passa do limite de crediário do operador (R$ 50): precisa de quem libere.
    expect(controller.creditNeedsRelease(6000), isTrue);
    controller.addPayment(Payment(method: PaymentMethod.storeCredit, amountCents: 6000, installments: controller.creditPlan(6000, 2)));
    expect(noticeCode(), 'FA845');
    expect(await controller.releaseCredit(6000, '3', '2468', ''), isNull);
    expect(noticeCode(), 'FA845');
    // Liberação à distância: o próprio operador não vale; quem tem limite que cobre, sim.
    controller.useRemoteRelease(database.userById(operatorId));
    expect(await controller.releaseCredit(6000, '', '', ''), isNull);
    expect(noticeCode(), 'FA845');
    controller.useRemoteRelease(database.userById(managerId));
    expect((await controller.releaseCredit(6000, '', '', 'Cliente antigo'))?.supervisorId, managerId);
    // Usada uma vez: sem código e PIN, não libera de novo.
    expect(await controller.releaseCredit(6000, '', '', ''), isNull);
    final release = await controller.releaseCredit(6000, '2', '2468', 'Cliente antigo');
    expect(release?.supervisorName, 'Gerente Centro');
    final plan = controller.creditPlan(6000, 2);
    expect([for (final i in plan) '${i.dueDate} ${i.amountCents}'], ['2026-12-10 3000', '2027-01-10 3000']);
    controller.addPayment(Payment(
      method: PaymentMethod.storeCredit, amountCents: 6000, installments: plan, dependentId: dependentId, dependentName: 'Filha',
      creditRelease: release,
    ));
    expect(controller.notice, isNull);
    await controller.finish();
    final payment = (outbox('sale').single['payments'] as List).single as Map<String, dynamic>;
    expect(payment['method'], 'store_credit');
    expect(payment['installments'], [
      {'number': 1, 'due_date': '2026-12-10', 'amount': 30.0},
      {'number': 2, 'due_date': '2027-01-10', 'amount': 30.0},
    ]);
    expect(payment['dependent_id'], dependentId);
    expect(payment['release'], {'supervisor_id': managerId, 'reason': 'Cliente antigo'});
    final printed = printer.printed[controller.lastSale!.code]!.map((line) => line.text).join('\n');
    expect(printed, contains('Crediário 2x'));
    expect(printed, contains('1/2  VENCE 10/12/2026'));
    expect(printed, contains('Comprado por Filha'));
    expect(printed, contains('Reconheço a compra no crediário.'));
    // Vencimentos em letra branca no fundo preto, de ponta a ponta, e o código de barras da venda.
    final lines = printer.printed[controller.lastSale!.code]!;
    final due = lines.where((line) => line.inverse).toList();
    expect(due.map((line) => line.text.trim().split(' ').first), ['1/2', '2/2']);
    expect(due.every((line) => line.bold && line.text.length == receiptBodyWidth), isTrue);
    expect(lines.where((line) => line.barcode).map((line) => line.text), [controller.lastSale!.code]);

    // A promissória recém-impressa já acha a venda, mesmo antes de subir.
    expect(database.creditSalesByCode(controller.lastSale!.code).single.customerId, customerId);
    expect(database.creditSalesByCode('9-000001'), isEmpty);

    // A venda ainda não subiu: o disponível já desconta.
    await sellItems(5);
    expect(controller.saleCredit!.availableCents, 4000);
    expect(controller.checkCreditPayment(5000, 1), isFalse);
    expect(noticeCode(), 'FA842');
    // Outras formas de pagamento não levam as parcelas.
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: 5000));
    await controller.finish();
    expect((outbox('sale').last['payments'] as List).single, isNot(contains('installments')));
  });

  test('crediário bloqueado ou com atraso além do prazo não vende; sem conta, também não', () async {
    start(credit(status: 'blocked'));
    await sellItems(1);
    expect(controller.checkCreditPayment(1000, 1), isFalse);
    expect(noticeCode(), 'FA840');
    database.close();

    start(credit(installments: [
      {'id': '019a0000-0000-7000-8000-000000000041', 'number': 1, 'due_date': '2026-10-10', 'amount': 20, 'principal_open': 20,
       'fee_base': 20, 'fee_paid': 0, 'interest_open': 0, 'accrued_until': '2026-10-10'},
    ]));
    await sellItems(1);
    expect(controller.saleCredit!.overdueDays, 45);
    expect(controller.checkCreditPayment(1000, 1), isFalse);
    expect(noticeCode(), 'FA841');
    database.close();

    start(null);
    await sellItems(1);
    expect(controller.cart.customer!.credit, isNull);
    expect(controller.checkCreditPayment(1000, 1), isFalse);
    expect(noticeCode(), 'FA834');
  });

  test('recebimento: abate encargos e parcela, vai para a gaveta e para a outbox; acima do devido, recusa', () async {
    start(credit(installments: [
      {'id': '019a0000-0000-7000-8000-000000000041', 'number': 1, 'due_date': '2026-11-14', 'amount': 50, 'principal_open': 50,
       'fee_base': 50, 'fee_paid': 0, 'interest_open': 0, 'accrued_until': '2026-11-14'},
    ]));
    await controller.login('3', '2468');
    controller.openShift(10000);
    expect(controller.creditCustomers('demonstra').map((c) => c.code), [1]);
    final found = controller.creditForReceipt(customerId)!;
    // 10 dias de atraso: multa de R$ 1,00 e juros de R$ 0,17.
    expect(found.account.summary(controller.creditToday).totalOpenCents, 5117);
    // No PIX, não há troco: acima do devido, recusa (no dinheiro, o que passa vira troco).
    expect(await controller.receiveCredit(customerId: customerId, amountCents: 5118, method: 'pix'), isFalse);
    expect(noticeCode(), 'FA844');
    final drawer = database.cashInDrawerCents(controller.session!.id);
    expect(await controller.receiveCredit(customerId: customerId, amountCents: 2000, method: 'cash'), isTrue);
    expect((outbox('credit_receipt').single['payments']! as List).single, containsPair('amount', 20.0));
    expect(outbox('credit_receipt').single, containsPair('customer_id', customerId));
    expect(outbox('credit_receipt').single, containsPair('expected_total', 51.17));
    expect(outbox('credit_payment'), isEmpty);
    expect(database.cashInDrawerCents(controller.session!.id) - drawer, 2000);
    final receipt = printer.printed['crediario']!.map((line) => line.text).join('\n');
    expect(receipt, contains('RECEBIMENTO DO CREDIÁRIO'));
    expect(receipt, contains('Multa e juros'));
    // O que ainda não subiu já abate: sobram R$ 31,17 (39% de tudo: abaixo do mínimo, o vencimento não muda).
    final left = controller.creditForReceipt(customerId)!.account;
    expect(left.summary(controller.creditToday).totalOpenCents, 3117);
    expect(left.installments.single.dueDate, '2026-11-14');
    expect(left.installments.single.lines.single.openCents, left.installments.single.principalOpenCents);
    // Pix não entra na gaveta.
    expect(await controller.receiveCredit(customerId: customerId, amountCents: 100, method: 'pix'), isTrue);
    expect(database.cashInDrawerCents(controller.session!.id) - drawer, 2000);
    // Com venda em andamento, não recebe.
    controller.scan('7890000000017');
    expect(await controller.receiveCredit(customerId: customerId, amountCents: 100, method: 'cash'), isFalse);
    expect(noticeCode(), 'FA998');
  });

  test('devolução de venda no crediário pode abater o crediário; de venda em dinheiro, não', () async {
    start(credit());
    await sellItems(2);
    final plan = controller.creditPlan(2000, 1);
    controller.addPayment(Payment(method: PaymentMethod.storeCredit, amountCents: 2000, installments: plan));
    await controller.finish();
    final creditSale = controller.lastSale!.code;
    await sellItems(1);
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: 1000));
    await controller.finish();
    final cashSale = controller.lastSale!.code;
    api.saleForReturnResponse[creditSale] = const ApiException('FA001');
    api.saleForReturnResponse[cashSale] = const ApiException('FA001');

    await controller.login('2', '2468');
    final sale = (await controller.findSaleForReturn(creditSale))!;
    expect(sale['has_store_credit'], isTrue);
    final itemId = (sale['items'] as List).single['id'] as String;
    final done = await controller.makeReturn(sale: sale, quantities: {itemId: 1000}, reason: 'Defeito', destination: 'store_credit');
    expect(done?.destination, 'store_credit');
    // O abatimento já conta no crediário do terminal: R$ 20 menos R$ 10.
    expect(controller.creditForReceipt(customerId)!.account.summary(controller.creditToday).principalOpenCents, 1000);

    final other = (await controller.findSaleForReturn(cashSale))!;
    final otherItem = (other['items'] as List).single['id'] as String;
    expect(await controller.makeReturn(sale: other, quantities: {otherItem: 1000}, reason: 'Defeito', destination: 'store_credit'), isNull);
    expect(noticeCode(), 'FA846');
  });

  testWidgets('tela: crediário só com conta; parcelas na tela; liberação pedida acima do limite', (tester) async {
    start(credit());
    await tester.runAsync(() => sellItems(2));
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('method-store_credit')));
    await tester.pump();
    expect(findText(r'Crediário: disponível R$ 100,00 de R$ 100,00'), findsOneWidget);
    expect(findText(r'1/1 vence 10/12/2026: R$ 20,00'), findsOneWidget);
    // Parte no crediário (o valor todo finalizaria a venda na hora).
    await tester.enterText(find.byKey(const Key('payment-amount')), '10,00');
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('add-payment')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('add-payment')));
    await tester.pump();
    expect(controller.cart.payments.single.method, PaymentMethod.storeCredit);
    expect(findText('Crediário 1x'), findsOneWidget);
    controller.cart.payments.clear();
    // Acima do limite do operador (R$ 50): abre a liberação.
    controller.setQuantity(controller.cart.lines.single, 6000);
    await tester.pump();
    await tester.enterText(find.byKey(const Key('payment-amount')), '60,00');
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('add-payment')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('add-payment')));
    await tester.pump();
    expect(find.byKey(const Key('credit-release-dialog')), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('tela: sem crediário, a forma não aparece', (tester) async {
    start(null);
    await tester.runAsync(() => sellItems(1));
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    expect(find.byKey(const Key('method-store_credit')), findsNothing);
    await tester.binding.setSurfaceSize(null);
  });

  // Duas vendas da central e os números do cliente: a primeira com dois produtos e duas parcelas (uma
  // vencida há 10 dias), a segunda com uma parcela.
  const i1 = '019a0000-0000-7000-8000-000000000041';
  const i2 = '019a0000-0000-7000-8000-000000000042';
  const i3 = '019a0000-0000-7000-8000-000000000043';
  const s1 = '019a0000-0000-7000-8000-000000000051';
  const s2 = '019a0000-0000-7000-8000-000000000052';
  Map<String, Object?> state(String id, String saleId, int number, String due, num amount) => {
    'id': id, 'sale_id': saleId, 'number': number, 'due_date': due, 'amount': amount, 'principal_open': amount,
    'fee_base': amount, 'fee_paid': 0, 'interest_open': 0, 'accrued_until': due,
  };
  Map<String, Object?> receivable() => {
    ...credit(installments: [
      state(i1, s1, 1, '2026-11-14', 50),
      state(i2, s1, 2, '2026-12-14', 50),
      state(i3, s2, 1, '2026-12-10', 30),
    ]),
    'credit_limit': 500,
    'sales': [
      {'sale_id': s1, 'code': '1-000101', 'sold_at': '2026-10-14T13:00:00Z', 'branch_name': 'Loja Centro', 'installment_count': 2,
       'items': [
         {'line': 1, 'product_id': dipirona, 'name': 'Dipirona 500 mg', 'quantity': 2, 'total': 60},
         {'line': 2, 'product_id': dipirona, 'name': 'Vitamina C', 'quantity': 1, 'total': 40},
       ]},
      {'sale_id': s2, 'code': '1-000102', 'sold_at': '2026-11-10T13:00:00Z', 'branch_name': 'Loja Norte', 'installment_count': 1,
       'items': [
         {'line': 1, 'product_id': dipirona, 'name': 'Dipirona 500 mg', 'quantity': 1, 'total': 30},
       ]},
    ],
    'stats': {'avg_payment_days': 2.5, 'paid_installments': 4, 'on_time_installments': 3, 'avg_ticket': 87.5, 'sales_count': 6, 'customer_group_name': 'Aposentados'},
  };

  test('cliente do recebimento: cadastro, números, linhas por produto e o que ainda não subiu', () async {
    start(receivable());
    await controller.login('3', '2468');
    controller.openShift(10000);
    final info = controller.creditCustomerInfo(customerId)!;
    expect(info.documentMasked, '111.***.***-35');
    expect(info.phone, '(41) 99999-8888');
    expect(info.address, 'Rua das Flores, 100 - Centro - Curitiba/PR');
    expect([info.abcCurve, info.groupName], ['A', 'Aposentados']);
    expect(info.ageOn(controller.creditToday), 45);
    expect(info.daysToBirthday(controller.creditToday), 6);
    expect(info.situation(info.account.summary(controller.creditToday)), 'Atrasado 10 dias');
    expect(info.account.stats.avgTicketCents, 8750);
    // 3 de 4 em dia (525), 10 dias de atraso (437,5) e R$ 370 livres de R$ 500 (222): 660.
    expect(info.score(info.account.summary(controller.creditToday)), 660);
    expect(controller.creditReceiptCustomers('demonstra').map((c) => c.code), [1]);
    // Uma linha por produto, em ordem de vencimento; o produto leva a parte dele na parcela.
    final lines = creditReceiptLines(info.account, controller.creditToday);
    expect([for (final line in lines) [line.cells[0], line.cells[1], line.cells[2], line.cells[5], line.cells[7], line.cells[13], line.cells[14]]], [
      ['14/11/2026', '1/2', '1-000101', 'Dipirona 500 mg', r'R$ 30,00', '10', 'Vencida'],
      ['14/11/2026', '1/2', '1-000101', 'Vitamina C', r'R$ 20,00', '10', 'Vencida'],
      ['10/12/2026', '1/1', '1-000102', 'Dipirona 500 mg', r'R$ 30,00', '', 'A vencer'],
      ['14/12/2026', '2/2', '1-000101', 'Dipirona 500 mg', r'R$ 30,00', '', 'A vencer'],
      ['14/12/2026', '2/2', '1-000101', 'Vitamina C', r'R$ 20,00', '', 'A vencer'],
    ]);
    // Multa e juros divididos entre os produtos: as linhas somam a parcela (R$ 51,17) e o total.
    expect(lines.take(2).map((line) => line.cells.sublist(9, 13)), [
      [r'R$ 30,00', r'R$ 0,60', r'R$ 0,11', r'R$ 30,71'],
      [r'R$ 20,00', r'R$ 0,40', r'R$ 0,06', r'R$ 20,46'],
    ]);
    expect(lines.fold(0, (sum, line) => sum + line.totalCents), controller.creditPlanOf(info.account).totalCents);
    // Venda no crediário feita aqui e ainda não devolvida pela central: aparece, mas não dá para marcar.
    controller.scan('7890000000017');
    identify();
    controller.startPayment();
    controller.skipInvoiceDocument();
    controller.addPayment(Payment(method: PaymentMethod.storeCredit, amountCents: 1000, installments: controller.creditPlan(1000, 1)));
    await controller.finish();
    final pending = creditReceiptLines(controller.creditCustomerInfo(customerId)!.account, controller.creditToday)
        .where((line) => line.state.pending)
        .toList();
    expect(pending.single.cells.sublist(5, 6), ['Venda ainda não enviada']);
    expect(pending.single.cells[14], 'Aguardando envio');
    expect(await controller.receiveCreditPayments(
      customerId: customerId,
      payments: [(method: 'cash', amountCents: 1000, cardBrand: null, authorizationCode: null)],
      picks: [(installmentId: pending.single.installmentId, line: null)],
    ), isFalse);
    expect(noticeCode(), 'FA296');
  });

  test('recebimento das parcelas marcadas em duas formas, com troco; as outras ficam como estavam', () async {
    start(receivable());
    await controller.login('3', '2468');
    controller.openShift(10000);
    final account = controller.creditForReceipt(customerId)!.account;
    expect(controller.creditSelectedCents(account, {i2, i3}), 8000);
    expect(await controller.receiveCreditPayments(
      customerId: customerId,
      payments: const [],
      picks: [(installmentId: i2, line: null)],
    ), isFalse);
    expect(await controller.receiveCreditPayments(
      customerId: customerId,
      payments: [(method: 'cash', amountCents: 100, cardBrand: null, authorizationCode: null)],
      picks: const [],
    ), isFalse);
    expect(noticeCode(), 'FA296');
    // Cartão acima do marcado: não há troco no cartão.
    expect(await controller.receiveCreditPayments(
      customerId: customerId,
      payments: [(method: 'credit_card', amountCents: 9000, cardBrand: 'Visa', authorizationCode: '123')],
      picks: [(installmentId: i2, line: null), (installmentId: i3, line: null)],
    ), isFalse);
    expect(noticeCode(), 'FA844');
    final drawer = database.cashInDrawerCents(controller.session!.id);
    expect(await controller.receiveCreditPayments(
      customerId: customerId,
      payments: [
        (method: 'pix', amountCents: 3000, cardBrand: null, authorizationCode: null),
        (method: 'cash', amountCents: 6000, cardBrand: null, authorizationCode: null),
      ],
      picks: [(installmentId: i2, line: null), (installmentId: i3, line: null)],
    ), isTrue);
    final sent = outbox('credit_receipt').single;
    expect((sent['payments']! as List).map((p) => [(p as Map)['method'], p['amount']]), [['pix', 30.0], ['cash', 50.0]]);
    expect(sent['lines'], [{'installment_id': i2}, {'installment_id': i3}]);
    expect([sent['waive_fee'], sent['waive_interest'], sent['discount'], sent['rounding'], sent['expected_total']], [false, false, 0.0, 0.0, 80.0]);
    expect(sent.containsKey('releases'), isFalse);
    // Na gaveta entra o dinheiro menos o troco.
    expect(database.cashInDrawerCents(controller.session!.id) - drawer, 5000);
    final receipt = printer.printed['crediario']!.map((line) => line.text).join('\n');
    expect(receipt, contains('Troco'));
    expect(receipt, matches(RegExp(r'PIX +R\$ 30,00')));
    expect(receipt, matches(RegExp(r'Dinheiro +R\$ 50,00')));
    // Só a parcela vencida (não marcada) continua em aberto, com os mesmos encargos.
    final after = controller.creditForReceipt(customerId)!.account;
    expect(after.installments.map((s) => s.id), [i1]);
    expect(after.summary(controller.creditToday).totalOpenCents, 5117);
  });

  testWidgets('tela: abre no cliente do atendimento, marca as parcelas, F10 e recebe', (tester) async {
    start(receivable());
    await tester.runAsync(() async {
      await controller.login('3', '2468');
      controller.openShift(10000);
    });
    identify();
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('credit-receipt-open')));
    await tester.pumpAndSettle();
    expect(findText('Receber crediário de Cliente Demonstração'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('credit-figure-score')), matching: findText('660 · Bom')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('credit-figure-situation')), matching: findText('Atrasado 10 dias')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('credit-figure-birthday')), matching: findText('Em 6 dias')), findsOneWidget);
    // Todas vêm marcadas (a pendente não conta); o botão desmarca e marca todas.
    expect(find.descendant(of: find.byKey(const Key('credit-figure-selected')), matching: findText(r'R$ 131,17')), findsOneWidget);
    expect(findText('Desmarcar todas'), findsOneWidget);
    await tester.tap(find.byKey(const Key('credit-check-toggle')));
    await tester.pump();
    expect(findText('Marcar todas'), findsOneWidget);
    // Sem nada marcado, o F10 avisa.
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('credit-receipt-error')), findsOneWidget);
    // Marca a parcela da segunda venda (3ª linha: uma linha por produto).
    await tester.tap(find.byKey(const Key('credit-check-2')));
    await tester.pump();
    expect(find.descendant(of: find.byKey(const Key('credit-figure-selected')), matching: findText(r'R$ 30,00')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('credit-payment-dialog')), findsOneWidget);
    expect(findText(r'Selecionado: R$ 30,00'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('credit-amount')), '50,00');
    await tester.pump();
    await tester.tap(find.byKey(const Key('credit-pay-add')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('credit-payment-dialog')), findsNothing);
    expect(find.byKey(const Key('credit-receipt-dialog')), findsNothing);
    final sent = outbox('credit_receipt').single;
    expect(sent['lines'], [{'installment_id': i3}]);
    expect((sent['payments']! as List).single, allOf(containsPair('method', 'cash'), containsPair('amount', 30.0)));
    expect(controller.info, contains(r'Troco: R$ 20,00'));
    await tester.binding.setSurfaceSize(null);
  });

  // ---- Recebimento por produto, amortização e abatimentos ----

  CreditReceiptPayment paid(String method, int cents) => (method: method, amountCents: cents, cardBrand: null, authorizationCode: null);

  /// O operador com estes limites; o gerente com os dele e a permissão de retirar multa e juros.
  void startWithLimits({Map<String, Object?> own = const {}, Map<String, Object?> manager = const {}, List<String> ownExtra = const []}) {
    start(receivable());
    database.applyPage(
      PullPage(format: 5, until: '11', items: [
        user(operatorId, 3, 'Operador Centro', own, extra: ownExtra),
        user(managerId, 2, 'Gerente Centro', manager, extra: const ['credit.waive_charges']),
      ]),
      now: synced,
    );
  }

  Future<void> openShift() async {
    await controller.login('3', '2468');
    controller.openShift(10000);
  }

  test('amortização: mesmo percentual, vencimento novo, e o segundo recebimento antes de enviar', () async {
    start(receivable());
    await openShift();
    // Só a Dipirona da parcela vencida (R$ 30,71 de R$ 51,17): R$ 30,00 passam de 50% da parcela inteira.
    expect(await controller.receiveCreditPayments(customerId: customerId, payments: [paid('cash', 3000)], picks: [(installmentId: i1, line: 1)]), isTrue);
    expect(outbox('credit_receipt').single['lines'], [{'installment_id': i1, 'line': 1}]);
    final account = controller.creditForReceipt(customerId)!.account;
    final state = account.installments.firstWhere((s) => s.id == i1);
    expect(state.dueDate, '2026-12-10');
    expect(account.summary(controller.creditToday).overdueDays, 0);
    expect(account.summary(controller.creditToday).totalOpenCents, 13117 - 3000);
    expect(state.lines.last, (line: 2, amountCents: 2000, openCents: 2000));
    expect(state.lines.fold(0, (sum, line) => sum + line.openCents), state.principalOpenCents);
    expect(printer.printed['crediario']!.map((line) => line.text).join('\n'), contains('Vencimento 14/11/2026 passa para 10/12/2026'));
    // Fecha e abre o PDV: a fila refaz a mesma conta.
    controller = controllerFor(database);
    await controller.login('3', '2468');
    final again = controller.creditForReceipt(customerId)!.account;
    expect(again.summary(controller.creditToday).totalOpenCents, 10117);
    // O resto da parcela, com a multa que sobrou, quita sem deixar centavo.
    final rest = controller.creditPlanOf(again, picks: [(installmentId: i1, line: null)]);
    expect(rest.dueCents, 5117 - 3000);
    expect(await controller.receiveCreditPayments(customerId: customerId, payments: [paid('pix', rest.dueCents)], picks: [(installmentId: i1, line: null)]), isTrue);
    expect(controller.creditForReceipt(customerId)!.account.installments.map((s) => s.id), [i2, i3]);
  });

  test('pagou menos que o mínimo da parcela inteira: abate e continua vencida', () async {
    start(receivable());
    await openShift();
    // R$ 20,46 da Vitamina C quitada, mas é só 40% da parcela.
    expect(await controller.receiveCreditPayments(customerId: customerId, payments: [paid('pix', 2046)], picks: [(installmentId: i1, line: 2)]), isTrue);
    final info = controller.creditCustomerInfo(customerId)!;
    expect(info.account.installments.firstWhere((s) => s.id == i1).dueDate, '2026-11-14');
    // O produto quitado não aparece mais; o outro continua com a parte dele.
    final lines = creditReceiptLines(info.account, controller.creditToday).where((line) => line.installmentId == i1).toList();
    expect(lines.map((line) => [line.line, line.totalCents]), [[1, 3071]]);
  });

  test('fila com recebimento antigo e novo: os dois abatem, e a gaveta conta cada dinheiro uma vez', () async {
    start(receivable());
    await openShift();
    final drawer = database.cashInDrawerCents(controller.session!.id);
    database.enqueue('credit_payment', {
      'id': '019a0000-0000-7000-8000-000000000099', 'cash_session_id': controller.session!.id, 'customer_id': customerId,
      'received_by': operatorId, 'received_at': now.toUtc().toIso8601String(), 'method': 'cash', 'amount': 10.0, 'installment_ids': [i3],
    }, now: now);
    now = now.add(const Duration(minutes: 1));
    expect(await controller.receiveCreditPayments(
      customerId: customerId,
      payments: [paid('cash', 1000), paid('pix', 500), paid('cash', 1500)],
      picks: [(installmentId: i3, line: null)],
    ), isTrue);
    // Faltavam R$ 20: R$ 10 de troco saem do último dinheiro.
    expect(database.cashInDrawerCents(controller.session!.id) - drawer, 1000 + 1000 + 500);
    expect(controller.info, contains(r'Troco: R$ 10,00'));
    expect(controller.creditForReceipt(customerId)!.account.installments.map((s) => s.id), [i1, i2]);
  });

  test('abatimentos: sem limite no perfil pede supervisor; vale até o valor liberado; vai no envio', () async {
    startWithLimits(manager: const {'credit_discount_percent': 10, 'credit_discount_amount': 5, 'credit_rounding': 1});
    await openShift();
    final account = controller.creditForReceipt(customerId)!.account;
    final picks = [(installmentId: i1, line: null as int?)];
    CreditReceiptPlan planOf(CreditAbatement a) => controller.creditPlanOf(account, picks: picks, abatement: a);
    const asked = CreditAbatement(waiveFee: true, waiveInterest: true, discountCents: 400, roundingCents: 50);
    final plan = planOf(asked);
    expect(plan.dueCents, 4550);
    expect(controller.creditAbatementNeeds(plan), CreditAbatementKind.values);
    Future<bool> receive(CreditAbatement a, Map<CreditAbatementKind, CreditAbatementRelease> releases) => controller.receiveCreditPayments(
      customerId: customerId, payments: [paid('pix', planOf(a).dueCents)], picks: picks, abatement: a, releases: releases,
    );
    expect(await receive(asked, const {}), isFalse);
    expect(noticeCode(), 'FA978');
    // O próprio operador não libera; PIN errado também não.
    expect(await controller.releaseCreditAbatements(CreditAbatementKind.values, plan, '3', '2468'), isNull);
    expect(noticeCode(), 'FA982');
    expect(await controller.releaseCreditAbatements(CreditAbatementKind.values, plan, '2', '1111'), isNull);
    // O gerente cobre 10%, mas só até R$ 5: vale o menor dos dois.
    final high = planOf(const CreditAbatement(discountCents: 501));
    expect(await controller.releaseCreditAbatements([CreditAbatementKind.discount], high, '2', '2468'), isNull);
    expect(noticeCode(), 'FA979');
    final releases = (await controller.releaseCreditAbatements(CreditAbatementKind.values, plan, '2', '2468'))!;
    expect(controller.creditAbatementNeeds(plan, releases), isEmpty);
    // Subiu depois de liberado: precisa de outra liberação, mesmo dentro do limite do gerente.
    expect(controller.creditAbatementNeeds(planOf(const CreditAbatement(discountCents: 401)), releases), [CreditAbatementKind.discount]);
    // Liberação forjada no nome do operador não vale.
    final own = {CreditAbatementKind.discount: (supervisorId: operatorId, supervisorName: 'X', cents: 9999, percentHundredths: 9999)};
    expect(controller.creditAbatementNeeds(planOf(const CreditAbatement(discountCents: 400)), own), [CreditAbatementKind.discount]);
    // À distância: um limite no pedido e a permissão de retirar multa e juros.
    final ask = controller.creditAbatementAsk(CreditAbatementKind.values, plan);
    expect([ask.permission, ask.limitType, ask.value], ['credit.waive_charges', 'credit_discount_percent', 8.0]);
    expect(await receive(asked, releases), isTrue);
    final sent = outbox('credit_receipt').single;
    expect([sent['waive_fee'], sent['waive_interest'], sent['discount'], sent['rounding'], sent['expected_total']], [true, true, 4.0, 0.5, 45.5]);
    expect(sent['releases'], {
      for (final kind in ['waiver', 'discount', 'rounding']) kind: {'supervisor_id': managerId},
    });
    final printed = printer.printed['crediario']!.map((line) => line.text).join('\n');
    expect(printed, matches(RegExp(r'Multa retirada +-R\$ 1,00')));
    expect(printed, matches(RegExp(r'Total a pagar +R\$ 45,50')));
    expect(printed, contains('Liberado por: Gerente Centro'));
    expect(controller.creditForReceipt(customerId)!.account.installments.map((s) => s.id), [i2, i3]);
  });

  test('o envio cabe no que a central aceita: até 20 formas, bandeira e autorização até 30 letras', () async {
    start(receivable());
    await openShift();
    final picks = [(installmentId: i3, line: null as int?)];
    expect(await controller.receiveCreditPayments(customerId: customerId, payments: [for (var i = 0; i < 21; i += 1) paid('cash', 100)], picks: picks), isFalse);
    expect(noticeCode(), 'FA972');
    expect(await controller.receiveCreditPayments(
      customerId: customerId, picks: picks,
      payments: [(method: 'credit_card', amountCents: 1000, cardBrand: 'V' * 40, authorizationCode: '9' * 40)],
    ), isTrue);
    final sent = (outbox('credit_receipt').single['payments']! as List).single as Map;
    expect([sent['card_brand'], sent['authorization_code']], ['V' * 30, '9' * 30]);
  });

  test('quem tem limite e permissão abate sozinho; o total que mudou ou zerou não recebe', () async {
    startWithLimits(own: const {'credit_discount_percent': 10, 'credit_discount_amount': 100, 'credit_rounding': 1}, ownExtra: const ['credit.waive_charges']);
    await openShift();
    final account = controller.creditForReceipt(customerId)!.account;
    CreditReceiptPlan planOf(int discount) => controller.creditPlanOf(account, picks: [(installmentId: i3, line: null)], abatement: CreditAbatement(discountCents: discount));
    expect(controller.creditAbatementNeeds(planOf(300)), isEmpty);
    expect(controller.creditAbatementNeeds(planOf(301)), [CreditAbatementKind.discount]);
    expect(await controller.receiveCreditPayments(customerId: customerId, payments: [paid('cash', 100)], expectedDueCents: 1), isFalse);
    expect(noticeCode(), 'FA348');
    expect(await controller.receiveCreditPayments(
      customerId: customerId, payments: [paid('cash', 100)], picks: [(installmentId: i3, line: null)], abatement: const CreditAbatement(discountCents: 3000),
    ), isFalse);
    expect(noticeCode(), 'FA980');
    expect(outbox('credit_receipt'), isEmpty);
  });

  test('central com os produtos e a multa que sobrou: usa o que ela mandou', () async {
    final data = receivable();
    data['installments'] = [
      {...state(i1, s1, 1, '2026-12-10', 50), 'principal_open': 21, 'fee_base': 0, 'fee_open': 0.4, 'interest_open': 0.06, 'accrued_until': '2026-11-24',
       'lines': [{'line': 1, 'amount': 30, 'open': 1}, {'line': 2, 'amount': 20, 'open': 20}]},
    ];
    start(data);
    await openShift();
    final info = controller.creditCustomerInfo(customerId)!;
    final lines = creditReceiptLines(info.account, controller.creditToday);
    expect(lines.map((line) => line.cells[9]), [r'R$ 1,00', r'R$ 20,00']);
    expect(lines.fold(0, (sum, line) => sum + line.totalCents), 2146);
  });

  Finder inside(String key, String text) => find.descendant(of: find.byKey(Key(key)), matching: findText(text));

  Future<void> openReceipt(WidgetTester tester, Size size) async {
    await tester.runAsync(openShift);
    identify();
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('credit-receipt-open')));
    await tester.pumpAndSettle();
  }

  Future<void> tapAsync(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.pump();
    await tester.tap(find.byKey(Key(key)));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
  }

  testWidgets('tela: desmarca um produto só, marcar traz a parcela toda, e as ações avisam que valem para ela inteira', (tester) async {
    start(receivable());
    controller = PosController(
      database: database, auth: PosAuth(database: database, clock: () => now), printer: () => printer, terminalNumber: () => 1, clock: () => now,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
    );
    await openReceipt(tester, const Size(1600, 1000));
    await tester.tap(find.byKey(const Key('credit-check-0')));
    await tester.pump();
    expect(inside('credit-figure-selected', r'R$ 100,46'), findsOneWidget);
    expect(inside('credit-figure-selected', '4 produtos de 3 parcelas'), findsOneWidget);
    await tapAsync(tester, 'credit-renegotiate');
    expect(find.byKey(const Key('credit-whole-installment')), findsOneWidget);
    expect(findTextContaining(r'3 parcelas marcadas: R$ 131,17 hoje'), findsOneWidget);
    await tester.tap(findText('Cancelar').last);
    await tester.pumpAndSettle();
    // Os dois produtos da parcela desmarcados; marcar um traz os dois de volta.
    await tester.tap(find.byKey(const Key('credit-check-1')));
    await tester.pump();
    expect(inside('credit-figure-selected', r'R$ 80,00'), findsOneWidget);
    await tester.tap(find.byKey(const Key('credit-check-1')));
    await tester.pump();
    expect(inside('credit-figure-selected', r'R$ 131,17'), findsOneWidget);
    await tapAsync(tester, 'credit-change-due');
    expect(find.byKey(const Key('credit-whole-installment')), findsNothing);
  });

  testWidgets('tela: desconto com liberação do supervisor, arredondamento sugerido e amortização confirmada', (tester) async {
    startWithLimits(manager: const {'credit_discount_percent': 10, 'credit_discount_amount': 50, 'credit_rounding': 1});
    await openReceipt(tester, const Size(1366, 768));
    // Só a parcela vencida: R$ 51,17.
    await tester.tap(find.byKey(const Key('credit-check-toggle')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('credit-check-0')));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    expect(findText('Retirar multa (R\$ 1,00)'), findsOneWidget);
    await tapAsync(tester, 'credit-waive-fee');
    await tester.enterText(find.byKey(const Key('credit-discount')), '10');
    await tester.pump();
    // 10% de R$ 50,17 para baixo: R$ 5,01.
    expect(findText(r'Total a pagar: R$ 45,16'), findsOneWidget);
    await tapAsync(tester, 'credit-rounding-suggested');
    expect(findText(r'Total a pagar: R$ 45,00'), findsOneWidget);
    expect(find.byKey(const Key('credit-abatement-release')), findsOneWidget);
    String amount() => tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('credit-amount')), matching: find.byType(EditableText))).controller.text;
    expect(amount(), '45,00');
    await tester.enterText(find.byKey(const Key('credit-amount')), '30,00');
    await tester.pump();
    // Lançar pede a liberação antes; sem ela, não lança.
    await tapAsync(tester, 'credit-pay-add');
    expect(find.byKey(const Key('release-code')), findsOneWidget);
    await tapAsync(tester, 'release-back');
    expect(find.byKey(const Key('credit-paid-0')), findsNothing);
    await tapAsync(tester, 'credit-pay-add');
    await tester.enterText(find.byKey(const Key('release-code')), '2');
    await tester.enterText(find.byKey(const Key('release-pin')), '2468');
    await tapAsync(tester, 'release-confirm');
    expect(find.byKey(const Key('credit-abatement-released')), findsOneWidget);
    expect(find.byKey(const Key('credit-paid-0')), findsOneWidget);
    // Menos que o total: mostra como fica; voltar não recebe.
    await tapAsync(tester, 'credit-confirm');
    expect(findText(r'Pago: R$ 30,00 de R$ 45,00 (66,66%)'), findsOneWidget);
    expect(findText(r'Continua em aberto: R$ 15,00'), findsOneWidget);
    expect(findText('Novo vencimento: 10/12/2026'), findsOneWidget);
    await tapAsync(tester, 'credit-amortization-back');
    expect(outbox('credit_receipt'), isEmpty);
    // Tirou o desconto: o arredondamento sai junto e o total volta.
    await tester.enterText(find.byKey(const Key('credit-discount')), '');
    await tester.pump();
    expect(findText(r'Total a pagar: R$ 50,17'), findsOneWidget);
    expect(findText(r'Lançado: R$ 30,00 · falta R$ 20,17'), findsOneWidget);
    await tapAsync(tester, 'credit-confirm');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('credit-receipt-dialog')), findsNothing);
    final sent = outbox('credit_receipt').single;
    expect([sent['waive_fee'], sent['waive_interest'], sent['discount'], sent['rounding'], sent['expected_total']], [true, false, 0.0, 0.0, 50.17]);
    expect(sent['releases'], {'waiver': {'supervisor_id': managerId}});
  });

  testWidgets('tela: Pix acima do total abatido não recebe; desconto maior que o total avisa', (tester) async {
    startWithLimits(own: const {'credit_discount_percent': 100, 'credit_discount_amount': 1000, 'credit_rounding': 100});
    await openReceipt(tester, const Size(1366, 768));
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    await tapAsync(tester, 'credit-method-pix');
    await tester.enterText(find.byKey(const Key('credit-amount')), '100,00');
    await tapAsync(tester, 'credit-pay-add');
    await tapAsync(tester, 'credit-discount-mode');
    await tester.enterText(find.byKey(const Key('credit-discount')), '50,00');
    await tester.pump();
    expect(findTextContaining('O lançado passa do total a pagar'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('credit-confirm'))).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('credit-discount')), '500,00');
    await tester.pump();
    expect(find.byKey(const Key('credit-abatement-error')), findsOneWidget);
    await tapAsync(tester, 'credit-confirm');
    expect(outbox('credit_receipt'), isEmpty);
  });

  testWidgets('tela: o QR do Pix acompanha o total abatido e some até o supervisor liberar', (tester) async {
    startWithLimits(manager: const {'credit_discount_percent': 10, 'credit_discount_amount': 50});
    const form = '019a0000-0000-7000-8000-0000000000b2';
    database.applyPage(
      PullPage(format: 5, until: '12', items: const [
        PullItem(type: 'payment_form', id: form, data: {
          'name': 'Pix da loja', 'kind': 'pix', 'position': 20,
          'pix_key': 'loja@exemplo.test', 'pix_name': 'Farmacia Exemplo', 'pix_city': 'Curitiba',
        }),
      ]),
      now: synced,
    );
    await openReceipt(tester, const Size(1366, 768));
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    await tapAsync(tester, 'credit-form-$form');
    expect(controller.pixCharge?.cents, 13117);
    expect(find.byKey(const Key('credit-pix-qr')), findsOneWidget);
    await tapAsync(tester, 'credit-discount-mode');
    await tester.enterText(find.byKey(const Key('credit-discount')), '1,17');
    await tester.pumpAndSettle();
    expect(controller.pixCharge, isNull);
    expect(find.byKey(const Key('credit-pix-qr')), findsNothing);
    await tapAsync(tester, 'credit-abatement-release');
    await tester.enterText(find.byKey(const Key('release-code')), '2');
    await tester.enterText(find.byKey(const Key('release-pin')), '2468');
    await tapAsync(tester, 'release-confirm');
    expect(controller.pixCharge?.cents, 13000);
    // Subiu depois de liberado: some de novo.
    await tester.enterText(find.byKey(const Key('credit-discount')), '2,00');
    await tester.pumpAndSettle();
    expect(controller.pixCharge, isNull);
  });

  testWidgets('tela: janela estreita e nome comprido cabem sem estourar', (tester) async {
    final data = receivable();
    final sales = (data['sales']! as List).cast<Map<String, Object?>>();
    (sales.first['items']! as List).cast<Map<String, Object?>>().first['name'] = 'Produto de nome muito comprido ' * 5;
    start(data);
    await openReceipt(tester, const Size(1024, 768));
    expect(tester.takeException(), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('credit-amount')), '60,00');
    await tapAsync(tester, 'credit-pay-add');
    await tapAsync(tester, 'credit-confirm');
    expect(find.byKey(const Key('credit-amortization-dialog')), findsOneWidget);
    expect(findTextContaining('não chegou a 50,00% da parcela'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('bloqueio por atraso em 0 dias: desligado', () {
    final policy = {'late_fee_percent': 2, 'monthly_interest_percent': 1, 'max_installments': 3, 'block_after_days': 0};
    final account = CreditAccount.fromJson({...receivable(), 'policy': policy})!;
    final summary = account.summary('2027-06-01');
    expect(summary.overdueDays, greaterThan(100));
    expect(summary.blockedByOverdue, isFalse);
    final blocking = CreditAccount.fromJson(receivable())!.summary('2027-06-01');
    expect(blocking.blockedByOverdue, isTrue);
  });

  test('ações do crediário no caixa: permissão, liberação, cliente da central e sem internet', () async {
    start(receivable());
    final service = CustomerService(api: api, database: database, accessToken: () async => 't');
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      clock: () => now,
      customers: service,
    );
    await controller.login('3', '2468');
    controller.openShift(10000);
    expect(controller.canEditCredit, isTrue);
    // O operador não tem a permissão: nem chega à central.
    expect(await controller.creditAction(customerId: customerId, kind: 'debit', data: const {'amount': 10}), 'FA002');
    expect(api.creditActions, isEmpty);
    // Liberado pelo gerente: vai com o gerente como responsável; o cliente devolvido fica guardado.
    final row = database.customerById(customerId)!;
    final updated = Map<String, dynamic>.from(row)..remove('id');
    updated['credit'] = {
      ...receivable(),
      'installments': [
        ...(receivable()['installments']! as List),
        state('019a0000-0000-7000-8000-000000000044', '019a0000-0000-7000-8000-000000000053', 1, '2026-12-24', 15),
      ],
    };
    api.creditActionResult = updated;
    final before = controller.creditCustomerInfo(customerId)!;
    expect(await controller.creditAction(
      customerId: customerId,
      kind: 'debit',
      data: const {'amount': 15, 'dueDate': '2026-12-24', 'reason': 'Taxa'},
      authorizedBy: managerId,
    ), isNull);
    expect(api.creditActions.single, {
      'customerId': customerId, 'operatorId': managerId, 'kind': 'debit',
      'data': {'amount': 15, 'dueDate': '2026-12-24', 'reason': 'Taxa'},
    });
    final after = controller.creditCustomerInfo(customerId)!;
    expect(identical(after, before), isFalse);
    expect(after.account.installments, hasLength(4));
    // Sem internet: aviso com o código do catálogo.
    api.creditActionFailure = const ApiException('FA001');
    expect(await controller.creditAction(customerId: customerId, kind: 'debit', data: const {}, authorizedBy: managerId), 'FA984');
    expect(noticeCode(), 'FA984');
  });

  test('prévia do reparcelamento: centavo na primeira, um mês entre elas, fim do mês', () {
    expect(renegotiationPlan(10001, 3, '2027-01-31'), [
      (dueDate: '2027-01-31', cents: 3335),
      (dueDate: '2027-02-28', cents: 3333),
      (dueDate: '2027-03-31', cents: 3333),
    ]);
  });

  testWidgets('tela: lançar débito com liberação do gerente; reparcelar mostra a prévia das marcadas', (tester) async {
    start(receivable());
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: () => printer,
      terminalNumber: () => 1,
      clock: () => now,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
    );
    await tester.runAsync(() async {
      await controller.login('3', '2468');
      controller.openShift(10000);
    });
    identify();
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('credit-receipt-open')));
    await tester.pumpAndSettle();
    // Reparcelar: as três marcadas, R$ 131,17 hoje, em 2 parcelas mensais.
    await tester.tap(find.byKey(const Key('credit-renegotiate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('credit-renegotiate-dialog')), findsOneWidget);
    expect(findText(r'3 parcelas marcadas: R$ 131,17 hoje, com multa e juros. Elas ficam como reparceladas.'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('credit-renegotiate-count')), '2');
    await tester.pump();
    expect(find.byKey(const Key('credit-renegotiate-row-1')), findsOneWidget);
    expect(tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('credit-renegotiate-amount-0')), matching: find.byType(EditableText))).controller.text, '65,59');
    expect(tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('credit-renegotiate-due-1')), matching: find.byType(EditableText))).controller.text, '24/01/2027');
    await tester.tap(findText('Cancelar').last);
    await tester.pumpAndSettle();
    // Débito: sem motivo, avisa; com motivo, o gerente libera e a central recebe.
    await tester.tap(find.byKey(const Key('credit-debit')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('credit-debit-amount')), '15,00');
    await tester.tap(find.byKey(const Key('credit-debit-confirm')));
    await tester.pump();
    expect(find.byKey(const Key('credit-edit-error')), findsOneWidget);
    expect(findTextContaining('FA302'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('credit-debit-reason')), 'Taxa de entrega');
    await tester.tap(find.byKey(const Key('credit-debit-confirm')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('release-code')), '2');
    await tester.enterText(find.byKey(const Key('release-pin')), '2468');
    await tester.tap(find.byKey(const Key('release-confirm')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('credit-debit-dialog')), findsNothing);
    expect(api.creditActions.single, {
      'customerId': customerId, 'operatorId': managerId, 'kind': 'debit',
      'data': {'amount': 15.0, 'dueDate': '2026-12-24', 'reason': 'TAXA DE ENTREGA'},
    });
    expect(find.byKey(const Key('credit-receipt-dialog')), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('tela: sem cliente no atendimento, escolhe na lista com os dados do cadastro', (tester) async {
    start(receivable());
    await tester.runAsync(() async {
      await controller.login('3', '2468');
      controller.openShift(10000);
    });
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('credit-receipt-open')));
    await tester.pumpAndSettle();
    expect(findText('111.***.***-35'), findsOneWidget);
    expect(findText('(41) 99999-8888'), findsOneWidget);
    expect(findText('Aposentados'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('credit-search')), 'demonstra');
    await tester.pump();
    await tester.tap(find.byKey(const Key('credit-customer-1')));
    await tester.pumpAndSettle();
    expect(findText('Receber crediário de Cliente Demonstração'), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('tela: o número da venda (leitor ou digitado) abre o cliente com só as parcelas dela marcadas', (tester) async {
    start(receivable());
    await tester.runAsync(() async {
      await controller.login('3', '2468');
      controller.openShift(10000);
    });
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.tap(find.byKey(const Key('credit-receipt-open')));
    await tester.pumpAndSettle();
    Future<void> search(String code) async {
      await tester.enterText(find.byKey(const Key('credit-search')), code);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
    }

    // Venda que não está aqui: avisa sem sair da busca.
    await search('1-000999');
    expect(find.byKey(const Key('credit-search-error')), findsOneWidget);
    expect(findTextContaining('1-000999'), findsWidgets);

    await search('1-000102');
    expect(findText('Receber crediário de Cliente Demonstração'), findsOneWidget);
    final selected = find.byKey(const Key('credit-figure-selected'));
    expect(find.descendant(of: selected, matching: findText(r'R$ 30,00')), findsOneWidget);

    // A sincronização não remarca as outras; marcar mais uma parcela soma à da venda.
    controller.clearNotice();
    await tester.pumpAndSettle();
    expect(find.descendant(of: selected, matching: findText(r'R$ 30,00')), findsOneWidget);
    await tester.tap(find.byKey(const Key('credit-check-0')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: selected, matching: findText(r'R$ 81,17')), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });
}
