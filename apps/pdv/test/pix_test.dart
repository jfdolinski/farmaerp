import 'package:farmaerp_pdv/display/sale_state.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pix.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Pix por QR Code: o caixa monta o "Pix copia e cola" (BR Code do Banco Central) com o valor, mostra
// o QR no pagamento e manda o mesmo para o tablet. O operador confere o comprovante e lança.
const cash = '019a0000-0000-7000-8000-0000000000b1';
const pixQr = '019a0000-0000-7000-8000-0000000000b2';
const pixPlain = '019a0000-0000-7000-8000-0000000000b3';

void main() {
  group('BR Code', () {
    test('igual ao exemplo do manual do Banco Central (sem valor, sem identificador)', () {
      expect(
        pixCode(key: '123e4567-e12b-12d1-a456-426655440000', receiver: 'Fulano de Tal', city: 'BRASILIA', cents: 0),
        '00020126580014br.gov.bcb.pix0136123e4567-e12b-12d1-a456-4266554400005204000053039865802BR'
        '5913Fulano de Tal6008BRASILIA62070503***63041D3D',
      );
    });

    test('valor com ponto e 2 casas, identificador da venda, nome e cidade sem acento e no tamanho', () {
      final code = pixCode(
        key: 'loja@exemplo.test', receiver: 'Farmácia São João da Esquina Ltda', city: 'São José dos Pinhais',
        cents: 1599, txid: 'CX4V000123',
      );
      expect(code, contains('540515.99'));
      expect(code, contains('5925Farmacia Sao Joao da Esqu'));
      expect(code, contains('6015Sao Jose dos Pi'));
      expect(code, contains('62140510CX4V000123'));
      expect(code, contains('0014br.gov.bcb.pix0117loja@exemplo.test'));
      // O CRC do fim confere com o resto.
      expect(code.substring(code.length - 4), crc16(code.substring(0, code.length - 4)));
      expect(pixCode(key: 'k@x.test', receiver: 'A', city: 'B', cents: 5), contains('54040.05'));
      expect(pixCode(key: 'k@x.test', receiver: 'A', city: 'B', cents: 123456), contains('54071234.56'));
    });

    test('identificador só com letras e números, até 25', () {
      expect(pixTxid('CX-4/V 000.123'), 'CX4V000123');
      expect(pixTxid('A' * 30), 'A' * 25);
      expect(pixCode(key: 'k@x.test', receiver: 'A', city: 'B', cents: 1, txid: '---'), contains('62070503***'));
    });
  });

  group('no pagamento', () {
    late LocalDatabase database;
    late PosController controller;

    setUpAll(() async {
      base.pin = await hashFor('2468');
    });

    setUp(() {
      database = base.seeded();
      database.applyPage(
        PullPage(format: 3, until: '12', items: [
          const PullItem(type: 'payment_form', id: cash, data: {'name': 'Dinheiro', 'kind': 'cash', 'position': 10}),
          const PullItem(type: 'payment_form', id: pixQr, data: {
            'name': 'Pix da loja', 'kind': 'pix', 'position': 20,
            'pix_key': 'loja@exemplo.test', 'pix_name': 'Farmacia Exemplo', 'pix_city': 'Curitiba',
          }),
          const PullItem(type: 'payment_form', id: pixPlain, data: {'name': 'PIX maquininha', 'kind': 'pix', 'position': 30}),
        ]),
        now: base.synced,
      );
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
        printer: FakePrinter.new,
        terminalNumber: () => 4,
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
      // Sem CPF na nota: a pergunta do pagamento já respondida.
      controller.skipInvoiceDocument();
      await tester.binding.setSurfaceSize(const Size(1500, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pump();
    }

    // Põe o valor direto no campo (como o operador digitando por cima).
    Future<void> amount(WidgetTester tester, String text) async {
      final field = find.descendant(of: find.byKey(const Key('payment-amount')), matching: find.byType(EditableText));
      tester.widget<EditableText>(field).controller.text = text;
      await tester.pump();
      await tester.pump();
    }

    test('a forma desce com o Pix; sem a chave, fica sem QR Code', () {
      final forms = {for (final form in database.paymentForms) form.id: form};
      expect([forms[pixQr]!.pixQrCode, forms[pixQr]!.pixKey, forms[pixQr]!.pixName, forms[pixQr]!.pixCity],
          [true, 'loja@exemplo.test', 'Farmacia Exemplo', 'Curitiba']);
      expect(forms[pixPlain]!.pixQrCode, isFalse);
      expect(forms[cash]!.pixQrCode, isFalse);
    });

    testWidgets('mostra o QR com o valor, manda para o tablet, copia, lança e finaliza', (tester) async {
      await paying(tester);
      expect(find.byKey(const Key('pix-qr')), findsNothing);
      await tester.tap(find.byKey(const Key('form-$pixQr')));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const Key('pix-qr')), findsOneWidget);
      expect(findTextContaining('Recebi o Pix'), findsOneWidget);
      final total = controller.cart.totalCents;
      expect(findTextContaining('Farmacia Exemplo'), findsOneWidget);

      // O tablet recebe o mesmo texto, com o valor que falta e o identificador da próxima venda.
      final charge = controller.pixCharge!;
      expect([charge.cents, charge.key, charge.receiver], [total, 'loja@exemplo.test', 'Farmacia Exemplo']);
      expect(charge.code, contains('0510CX4V${database.nextSaleNumber.toString().padLeft(6, '0')}'));
      final state = displayStateOf(controller);
      expect([state.pixCode, state.pixCents, state.pixReceiver], [charge.code, total, 'Farmacia Exemplo']);
      expect(state.toJson()['pix'], charge.code);

      // Outro valor: outro QR (no caixa e no tablet).
      await amount(tester, '5,00');
      expect(controller.pixCharge!.cents, 500);
      expect(displayStateOf(controller).pixCents, 500);

      // Copiar leva o texto inteiro, sem mudar letras.
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.ensureVisible(find.byKey(const Key('pix-copy')));
      await tester.tap(find.byKey(const Key('pix-copy')));
      await tester.pump();
      expect(copied, controller.pixCharge!.code);
      expect(findTextContaining('copiado'), findsOneWidget);

      // Valor zero: sem QR.
      await amount(tester, '0');
      expect(find.byKey(const Key('pix-qr')), findsNothing);
      expect(find.byKey(const Key('pix-empty')), findsOneWidget);
      expect(controller.pixCharge, isNull);
      expect(displayStateOf(controller).pixCode, isEmpty);

      // Lança o total: a venda finaliza com a forma Pix.
      await amount(tester, (total / 100).toStringAsFixed(2).replaceAll('.', ','));
      await tester.ensureVisible(find.byKey(const Key('add-payment')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('add-payment')));
      await tester.pump();
      for (var i = 0; i < 5 && controller.lastSale == null; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      expect(controller.lastSale, isNotNull);
      final sale = database.nextOutboxBatch().where((item) => item.kind == 'sale').single.payload;
      final payment = (sale['payments'] as List).single as Map;
      expect([payment['method'], payment['payment_form_id']], ['pix', pixQr]);
      // Fora do pagamento, o tablet não mostra Pix.
      await tester.pump();
      expect(displayStateOf(controller).pixCode, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    });

    testWidgets('trocar para outra forma tira o QR do caixa e do tablet; Pix sem chave não mostra QR', (tester) async {
      await paying(tester);
      await tester.tap(find.byKey(const Key('form-$pixQr')));
      await tester.pump();
      await tester.pump();
      expect(controller.pixCharge, isNotNull);
      await tester.tap(find.byKey(const Key('form-$pixPlain')));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const Key('pix-qr')), findsNothing);
      expect(findTextContaining('Recebi o Pix'), findsNothing);
      expect(controller.pixCharge, isNull);
      await tester.tap(find.byKey(const Key('form-$pixQr')));
      await tester.pump();
      await tester.pump();
      expect(controller.pixCharge, isNotNull);
      // Voltou aos itens: o tablet sai do Pix.
      controller.backToItems();
      await tester.pump();
      await tester.pump();
      expect(displayStateOf(controller).pixCode, isEmpty);
      // Mesmo com um Pix esquecido, fora do pagamento o tablet não mostra.
      controller.pixCharge = const PixCharge(key: 'k@x.test', receiver: 'A', city: 'B', cents: 100);
      expect(displayStateOf(controller).pixCode, isEmpty);
    });
  });
}
