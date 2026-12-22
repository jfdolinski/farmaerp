import 'dart:convert';

import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/fiscal/nfce_emitter.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/cart_snapshot.dart';
import 'package:farmaerp_pdv/pos/invoice_document_dialog.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// CPF ou CNPJ na nota (Nota Paraná e programas parecidos): a loja oferece, o consumidor escolhe. O
// documento vai no dest da NFC-e, fica na venda local e sobe à central pela outbox.
void main() {
  late LocalDatabase database;
  late PosController controller;
  late _Api api;

  setUpAll(() async => base.pin = await hashFor('2468'));

  setUp(() {
    database = base.seeded();
    api = _Api();
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
      clock: () => base.synced.add(const Duration(minutes: 5)),
    );
  });
  tearDown(() => database.close());

  Future<void> openSale() async {
    await controller.login('3', '2468');
    controller.openShift(0);
    await controller.identifySeller('3');
    controller.scan('7890000000017');
  }

  Future<void> pay() async {
    controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
    await controller.finish();
  }

  List<Map<String, dynamic>> documents() => [
    for (final item in database.nextOutboxBatch(maxItems: 1000))
      if (item.kind == 'sale_invoice_document') item.payload,
  ];

  test('pergunta uma vez no pagamento; inválido é FA902; vai na venda, na outbox e na reimpressão', () async {
    await openSale();
    expect(controller.asksInvoiceDocument, isFalse);
    controller.startPayment();
    expect(controller.asksInvoiceDocument, isTrue);
    expect(controller.setInvoiceDocument('111.444.777-34'), 'FA902');
    expect([controller.cart.invoiceDocument, controller.asksInvoiceDocument], [null, true]);
    controller.skipInvoiceDocument();
    expect(controller.asksInvoiceDocument, isFalse);
    controller.backToItems();
    controller.startPayment();
    expect(controller.asksInvoiceDocument, isFalse);
    // A qualquer momento antes de fechar: com máscara ou sem.
    expect(controller.setInvoiceDocument('111.444.777-35'), isNull);
    expect(controller.cart.invoiceDocument, '11144477735');

    // Venda guardada no meio (queda de energia) volta com o documento e a resposta.
    final snapshot = jsonDecode(jsonEncode(cartSnapshot(controller.cart, paying: true))) as Map<String, dynamic>;
    final restored = Cart();
    restoreCartSnapshot(snapshot, restored, database);
    expect([restored.invoiceDocument, restored.invoiceDocumentAsked], ['11144477735', true]);

    await pay();
    final sent = documents();
    expect(sent, hasLength(1));
    expect(sent.single['document'], '11144477735');
    final saleId = sent.single['sale_id'] as String;
    expect(database.saleForNote(saleId)!.invoiceDocument, '11144477735');
    expect(cartForSale(database, saleId)!.invoiceDocument, '11144477735');
    // Venda nova começa sem documento e pergunta de novo.
    expect([controller.cart.invoiceDocument, controller.cart.invoiceDocumentAsked], [null, false]);
  });

  test('sem CPF: nada sobe e a reimpressão sai sem documento', () async {
    await openSale();
    controller.startPayment();
    controller.skipInvoiceDocument();
    await pay();
    expect(documents(), isEmpty);
    final saleId = database.nextOutboxBatch(maxItems: 1000).firstWhere((item) => item.kind == 'sale').payload['id'] as String;
    expect(database.saleForNote(saleId)!.invoiceDocument, '');
    expect(cartForSale(database, saleId)!.invoiceDocument, isNull);
  });

  test('cliente identificado: o CPF do cadastro já vem na nota; tirar e trocar valem', () async {
    await openSale();
    await controller.selectCustomer(base.customerId);
    expect(controller.cart.customer?.id, base.customerId);
    expect(controller.cart.invoiceDocument, '11144477735');
    controller.startPayment();
    expect(controller.asksInvoiceDocument, isFalse);
    expect(controller.setInvoiceDocument(null), isNull);
    expect(controller.cart.invoiceDocument, isNull);
    expect(controller.setInvoiceDocument('11.222.333/0001-81'), isNull);
    expect(controller.cart.invoiceDocument, '11222333000181');
    // CNPJ com letras (CNPJ alfanumérico).
    expect(controller.setInvoiceDocument('12.abc.345/01de-35'), isNull);
    expect(controller.cart.invoiceDocument, '12ABC34501DE35');
    expect(controller.setInvoiceDocument('12ABC34501DE36'), 'FA902');
  });

  group('janela', () {
    Future<void> show(WidgetTester tester, {bool asking = false}) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            key: const Key('open'),
            onPressed: () => showInvoiceDocumentDialog(context, controller, asking: asking),
            child: const Text('abrir'),
          ),
        ),
      ));
      await tester.tap(find.byKey(const Key('open')));
      await tester.pumpAndSettle();
    }

    testWidgets('Esc segue sem; inválido mostra o erro; válido com cadastro oferece identificar', (tester) async {
      await tester.runAsync(openSale);
      controller.startPayment();
      await show(tester, asking: true);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('invoice-document-field')), findsNothing);
      expect([controller.cart.invoiceDocument, controller.asksInvoiceDocument], [null, false]);

      await show(tester);
      await tester.enterText(find.byKey(const Key('invoice-document-field')), '11144477734');
      await tester.tap(find.byKey(const Key('invoice-document-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('invoice-document-error')), findsOneWidget);
      api.found = true;
      await tester.enterText(find.byKey(const Key('invoice-document-field')), '111.444.777-35');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(controller.cart.invoiceDocument, '11144477735');
      await tester.tap(find.byKey(const Key('invoice-document-identify')));
      await tester.pumpAndSettle();
      expect(controller.cart.customer?.id, base.customerId);
      expect(find.byKey(const Key('invoice-document-identify')), findsNothing);
    });

    testWidgets('o campo fica afastado do texto de cima: o rótulo não encosta nele', (tester) async {
      await tester.runAsync(openSale);
      controller.startPayment();
      await show(tester, asking: true);
      final question = tester.getRect(find.textContaining('PERGUNTE A ELE'));
      final label = tester.getRect(find.descendant(of: find.byKey(const Key('invoice-document-field')), matching: find.text('CPF OU CNPJ')));
      expect(label.top - question.bottom, greaterThanOrEqualTo(8));
    });

    testWidgets('a pergunta fecha sozinha quando o cliente responde no tablet', (tester) async {
      await tester.runAsync(openSale);
      controller.startPayment();
      await show(tester, asking: true);
      expect(find.byKey(const Key('invoice-document-field')), findsOneWidget);
      controller.setInvoiceDocument('11144477735');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('invoice-document-field')), findsNothing);
      expect(controller.cart.invoiceDocument, '11144477735');
    });
  });
}

class _Api extends FakeApi {
  bool found = false;

  @override
  Future<List<CustomerSummary>> searchCustomers({required String accessToken, required String query}) async =>
      [if (found) const CustomerSummary(id: base.customerId, code: 77, personType: 'individual', name: 'Fulana de Teste')];

  @override
  Future<PullItem> customer({required String accessToken, required String id}) async =>
      PullItem(type: 'customer', id: id, data: const {'code': 77, 'person_type': 'individual', 'name': 'Fulana de Teste', 'document': '11144477735', 'search_text': 'fulana de teste'});
}
