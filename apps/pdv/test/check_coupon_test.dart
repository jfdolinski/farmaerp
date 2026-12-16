import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/quote_panels.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/scan_code.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart' show ApiException;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pos_test.dart' show FakePrinter, hashFor;

// Cupom de conferência: os códigos que ele imprime (vendedor, CPF/CNPJ na nota, produto com a
// quantidade) e a leitura deles no caixa, de cima para baixo, numa venda nova. Dados de teste: CPF
// 111.444.777-35 e CNPJ 11.222.333/0001-81.

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const clerkId = '019a0000-0000-7000-8000-0000000000c1';
const stockistId = '019a0000-0000-7000-8000-0000000000c2';
const dipirona = '019a0000-0000-7000-8000-000000000027';
const caixa = '019a0000-0000-7000-8000-000000000028';
const granel = '019a0000-0000-7000-8000-000000000029';
const clonazepam = '019a0000-0000-7000-8000-000000000033';
const entrega = '019a0000-0000-7000-8000-000000000034';
const batchClz = '019a0000-0000-7000-8000-000000000036';
const codeClz = '2900000000018';

final synced = DateTime(2026, 12, 16, 10);
late String pin;

PullItem user(String id, int code, String name, List<String> permissions) => PullItem(type: 'user', id: id, data: {
  'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': permissions, 'limits': const {}, 'pin_hash': pin,
});

PullItem product(String id, int code, String name, List<Map<String, Object?>> barcodes, {String? controlledClass, bool batches = false}) =>
    PullItem(type: 'product', id: id, data: {
      'code': code, 'name': name, 'status': 'active', 'price': 10, 'fraction_quantity': 1, 'batch_required': batches,
      'controlled_class': controlledClass, 'max_discount': 20, 'barcodes': barcodes, 'taxes': const [],
    });

LocalDatabase seeded({bool pinRequired = false, String? fixedSeller}) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 3, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'terminal_profile': 'cashier',
        'seller_pin_required': pinRequired,
        'delivery_fee_product_id': entrega,
        'fixed_seller_id': ?fixedSeller,
      }),
      user(operatorId, 3, 'Operador Centro', const ['sales.sell', 'pdv.sales_search']),
      user(clerkId, 42, 'Balconista Ana', const ['sales.sell']),
      user(stockistId, 7, 'Estoquista', const ['stock.view']),
      product(dipirona, 1, 'Dipirona 500 mg', [
        {'id': '019a0000-0000-7001-8000-000000000027', 'code': '7890000000017', 'is_primary': true, 'fraction_quantity': null},
      ]),
      // Só o código da caixa com 12: o cupom usa o código interno.
      product(caixa, 2, 'Fralda pacote', [
        {'id': '019a0000-0000-7001-8000-000000000028', 'code': '17890000000014', 'is_primary': true, 'fraction_quantity': 12},
      ]),
      product(granel, 5, 'Algodão a granel', const []),
      product(clonazepam, 4, 'Clonazepam 2 mg', [
        {'id': '019a0000-0000-7001-8000-000000000033', 'code': '7890000000055', 'is_primary': true, 'fraction_quantity': null},
      ], controlledClass: 'B1', batches: true),
      product(entrega, 9, 'Taxa de entrega', const []),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: caixa, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: granel, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: clonazepam, data: {
        'quantity': 5,
        'batches': [
          {'id': batchClz, 'number': 'CLZ02', 'expires_on': '2031-01-31', 'quantity': 5, 'barcode': codeClz},
        ],
      }),
    ]),
    now: synced,
  );
  return database;
}

/// Dados do cupom como a central devolve (app.pdv_sale_check_coupon).
Map<String, dynamic> couponData({String? document = '11144477735', Map<String, dynamic>? seller = const {'code': 42, 'name': 'Balconista Ana'}}) => {
  'sale_id': '019a0000-0000-7000-8000-0000000000f1',
  'sale_code': '1-000123',
  'sold_at': '2026-12-16T13:05:00Z',
  'company': {'trade_name': 'Farmácia Demonstração', 'legal_name': 'Farmácia Demonstração Ltda'},
  'branch': {'name': 'Loja Centro'},
  'terminal': {'name': 'Caixa 2', 'number': 2},
  'document': {'model': '65', 'series': 1, 'number': 77, 'status': 'authorized'},
  'seller': seller,
  'invoice_document': document,
  'items': [
    {'line': 1, 'product_id': dipirona, 'product_code': 1, 'product_name': 'Dipirona 500 mg', 'quantity': 3, 'batch_number': null, 'scan_code': '7890000000017'},
    {'line': 2, 'product_id': caixa, 'product_code': 2, 'product_name': 'Fralda pacote', 'quantity': 1, 'batch_number': null, 'scan_code': '2'},
    {'line': 3, 'product_id': granel, 'product_code': 5, 'product_name': 'Algodão a granel', 'quantity': 0.5, 'batch_number': null, 'scan_code': '5'},
    {'line': 4, 'product_id': clonazepam, 'product_code': 4, 'product_name': 'Clonazepam 2 mg', 'quantity': 2, 'batch_number': 'CLZ02', 'scan_code': codeClz},
    {'line': 5, 'product_id': entrega, 'product_code': 9, 'product_name': 'Taxa de entrega', 'quantity': 1, 'batch_number': null, 'scan_code': '9'},
  ],
};

void main() {
  setUpAll(() async => pin = await hashFor('2468'));

  group('códigos do cupom de conferência', () {
    test('reconhece vendedor, CPF/CNPJ e produto com quantidade; o resto é produto ou nome', () {
      expect((parseScanCode('V42') as SellerScan).code, 42);
      expect((parseScanCode(' v7 ') as SellerScan).code, 7);
      expect((parseScanCode('C11144477735') as InvoiceDocumentScan).document, '11144477735');
      expect((parseScanCode('c11222333000181') as InvoiceDocumentScan).document, '11222333000181');
      // CNPJ alfanumérico (letras nas 12 primeiras posições).
      expect((parseScanCode('C12ABC34501DE35') as InvoiceDocumentScan).document, '12ABC34501DE35');
      final three = parseScanCode('3*7890000000017') as QuantityScan;
      expect([three.quantityMilli, three.code], [3000, '7890000000017']);
      expect((parseScanCode('0,5*5') as QuantityScan).quantityMilli, 500);
      expect((parseScanCode('1.25*5') as QuantityScan).quantityMilli, 1250);
      expect((parseScanCode('2*$codeClz') as QuantityScan).code, codeClz);
      expect((parseScanCode('0*5') as QuantityScan).quantityMilli, 0);
      for (final text in ['7890000000017', 'Vitamina C', 'V', 'V4a', 'C123', 'C1114447773', 'dip 500', '*5', '3*', 'O1-000123', '3x5']) {
        expect(parseScanCode(text), isNull, reason: text);
      }
    });

    test('o texto impresso volta à mesma quantidade quando é lido', () {
      expect(sellerScanText(42), 'V42');
      expect(invoiceDocumentScanText('111.444.777-35'), 'C11144477735');
      expect(itemScanText(1000, '7890000000017'), '7890000000017');
      expect(itemScanText(3000, '7890000000017'), '3*7890000000017');
      expect(itemScanText(500, '5'), '0,5*5');
      expect(itemScanText(1250, '5'), '1,25*5');
      for (final milli in [2000, 500, 1250, 12345, 99999000]) {
        final read = parseScanCode(itemScanText(milli, '7890000000017')) as QuantityScan;
        expect(read.quantityMilli, milli);
      }
    });

    test('enquanto o leitor digita, a tela não sugere produtos', () {
      for (final text in ['V4', 'C111', 'C11144477735', '3*', '3*789', '0,5*']) {
        expect(looksLikeScanCode(text), isTrue, reason: text);
      }
      for (final text in ['Vitamina C', 'dip', 'Cloreto', 'v12 cápsulas']) {
        expect(looksLikeScanCode(text), isFalse, reason: text);
      }
    });
  });

  group('cupom impresso', () {
    test('cabeçalho, vendedor, CPF mascarado e um código por produto; sem a taxa de entrega', () {
      final lines = buildSaleCheckCoupon(couponData(), deliveryFeeProductId: entrega);
      final texts = receiptTexts(lines);
      expect(texts, containsAll([
        'Farmácia Demonstração', 'Loja Centro', 'CUPOM DE CONFERÊNCIA', 'Não é documento fiscal',
        'Vendedor: 42 - Balconista Ana', 'CPF na nota: ***.444.777-35', 'Passe os códigos na nova venda, de cima para baixo.',
        '1 Dipirona 500 mg', '  Qtd. 3', '  Qtd. 0,5', '  Qtd. 2 · Lote CLZ02',
      ]));
      expect(texts, contains(allOf(startsWith('Venda 1-000123'), endsWith('16/12/2026 ${DateTime.parse('2026-12-16T13:05:00Z').toLocal().hour.toString().padLeft(2, '0')}:05'))));
      expect(texts, contains(allOf(startsWith('Caixa 2'), endsWith('NFC-e 77 Série 1'))));
      // Os códigos, na ordem de leitura.
      final codes = [for (final line in lines) if (line.barcode) line.text];
      expect(codes, ['V42', 'C11144477735', '3*7890000000017', '2', '0,5*5', '2*$codeClz']);
      // O CPF só nas barras: nenhum texto do papel traz o número inteiro.
      final cpf = lines.singleWhere((line) => line.text == 'C11144477735');
      expect(cpf.barcodeText, isFalse);
      expect(texts.where((text) => text.contains('11144477735')), isEmpty);
      expect(texts.where((text) => text.contains('Taxa de entrega')), isEmpty);
      // Na térmica, o código do CPF sai sem o texto embaixo (GS H 0); os outros com o texto (GS H 2).
      final bytes = encodeEscPos(lines);
      String hex(List<int> values) => values.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
      final all = hex(bytes);
      final cpfBars = hex([0x1D, 0x48, 0, 0x1D, 0x6B, 73, 'C11144477735'.length + 2, 0x7B, 0x42, ...'C11144477735'.codeUnits]);
      final sellerBars = hex([0x1D, 0x48, 2, 0x1D, 0x6B, 73, 5, 0x7B, 0x42, ...'V42'.codeUnits]);
      expect(all, contains(cpfBars));
      expect(all, contains(sellerBars));
    });

    test('CNPJ na nota, venda sem vendedor e sem nota', () {
      final data = couponData(document: '11222333000181', seller: null)..['document'] = null;
      final lines = buildSaleCheckCoupon(data);
      final texts = receiptTexts(lines);
      expect(texts, contains('CNPJ na nota: **.222.333/0001-81'));
      expect(texts, contains(allOf(startsWith('Caixa 2'), endsWith('Sem nota'))));
      expect(texts.where((text) => text.startsWith('Vendedor')), isEmpty);
      final codes = [for (final line in lines) if (line.barcode) line.text];
      expect(codes.first, 'C11222333000181');
      // Sem a taxa de entrega configurada, ela também sai (o caixa recusa na leitura).
      expect(codes.last, '9');
    });

    test('a 2ª via da central: QR Code e consulta saem do XML guardado', () {
      const xml = '<nfeProc><NFe><infNFe Id="NFe1"><ide/></infNFe><infNFeSupl><qrCode><![CDATA[https://qr.exemplo/?p=123|2|2]]></qrCode>'
          '<urlChave>https://consulta.exemplo</urlChave></infNFeSupl></NFe></nfeProc>';
      final nfce = centralNfce({
        'id': '019a0000-0000-7000-8000-0000000000f2', 'sale_id': '019a0000-0000-7000-8000-0000000000f1', 'model': '65', 'series': 999,
        'number': 12, 'access_key': '3' * 44, 'environment': 2, 'emission_type': 1, 'status': 'authorized', 'protocol': '135260000000123',
        'status_code': '100', 'reason': null, 'xml': xml, 'emitted_at': '2026-12-16T13:05:00Z', 'authorized_at': '2026-12-16T13:05:02Z',
        'simulated': true,
      });
      expect([nfce.qrCode, nfce.consultUrl, nfce.simulated, nfce.printable], ['https://qr.exemplo/?p=123|2|2', 'https://consulta.exemplo', true, true]);
      expect(nfce.authorizedAt, DateTime.parse('2026-12-16T13:05:02Z'));
    });
  });

  group('leitura no caixa', () {
    late LocalDatabase database;
    late PosController controller;

    PosController build(LocalDatabase db, {Future<Map<String, dynamic>> Function(String userId, String saleId, String print)? fetch}) => PosController(
      database: db,
      auth: PosAuth(database: db, clock: () => synced.add(const Duration(minutes: 5))),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      clock: () => synced.add(const Duration(minutes: 5)),
      fetchSalePrint: fetch,
    );

    String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');

    Future<void> open({bool pinRequired = false, String? fixedSeller}) async {
      final db = seeded(pinRequired: pinRequired, fixedSeller: fixedSeller);
      addTearDown(db.close);
      database = db;
      controller = build(database);
      await controller.login('3', '2468');
      controller.openShift(0);
    }

    test('passar o cupom de cima para baixo repõe vendedor, CPF, produtos, quantidades e lote', () async {
      await open();
      // A venda nova começa sem vendedor: o V42 já serve.
      for (final line in buildSaleCheckCoupon(couponData(), deliveryFeeProductId: entrega)) {
        if (!line.barcode) continue;
        controller.scan(line.text);
        await pumpEventQueue();
        expect(noticeCode(), isNull, reason: line.text);
      }
      expect(controller.seller?.id, clerkId);
      expect(controller.cart.invoiceDocument, '11144477735');
      final lines = {for (final line in controller.cart.lines) line.product.id: line};
      expect(lines.keys, [dipirona, caixa, granel, clonazepam]);
      expect(lines[dipirona]!.quantityMilli, 3000);
      expect(lines[caixa]!.quantityMilli, 1000);
      expect(lines[granel]!.quantityMilli, 500);
      // Controlado: entra com o lote lido; a receita é pedida no fluxo normal.
      expect([lines[clonazepam]!.quantityMilli, lines[clonazepam]!.batchId], [2000, batchClz]);
      expect(lines[clonazepam]!.controlled, isNull);
    });

    test('vendedor no meio da venda: troca sem perder os itens; com PIN na filial, o painel pede o PIN', () async {
      await open();
      expect(await controller.identifySeller('3'), isTrue);
      controller.scan('2*7890000000017');
      controller.scan('V42');
      await pumpEventQueue();
      expect([controller.seller?.id, controller.cart.lines.single.quantityMilli], [clerkId, 2000]);
      // O mesmo vendedor de novo: só confirma.
      controller.scan('v42');
      expect([controller.seller?.id, controller.info], [clerkId, 'Vendedor: Balconista Ana.']);

      await open(pinRequired: true);
      expect(await controller.identifySeller('3', '2468'), isTrue);
      controller.scan('7890000000017');
      controller.scan('V42');
      expect([controller.seller, controller.pendingSellerCode, controller.cart.lines.length], [null, '42', 1]);
      expect(controller.info, contains('digite o PIN'));
      expect(await controller.identifySeller('42', '2468'), isTrue);
      expect([controller.seller?.id, controller.pendingSellerCode], [clerkId, null]);
    });

    test('terminal com vendedor padrão e PIN na filial: o vendedor lido espera o PIN sem o padrão voltar', () async {
      await open(pinRequired: true, fixedSeller: operatorId);
      expect(controller.seller?.id, operatorId);
      controller.scan('7890000000017');
      controller.scan('V42');
      expect([controller.seller, controller.pendingSellerCode], [null, '42']);
      // O padrão não volta enquanto o PIN não vem (nem numa leitura de produto).
      controller.scan('7890000000017');
      expect([noticeCode(), controller.seller, controller.cart.lines.single.quantityMilli], ['FA881', null, 1000]);
      expect(await controller.identifySeller('42', '2468'), isTrue);
      expect(controller.seller?.id, clerkId);
    });

    testWidgets('tela: V42 no campo de leitura com PIN na filial abre o painel com o código e o cursor no PIN', (tester) async {
      await tester.runAsync(() async {
        await open(pinRequired: true);
        await controller.identifySeller('3', '2468');
      });
      await tester.binding.setSurfaceSize(const Size(1600, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('scan-field')), 'V42');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      EditableText field(String key) => tester.widget<EditableText>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(EditableText)));
      expect(field('seller-code').controller.text, '42');
      expect(field('seller-pin').focusNode.hasFocus, isTrue);
      expect(controller.cart.isEmpty, isTrue);
    });

    test('códigos que não valem: o aviso com o código do erro e nada muda', () async {
      await open();
      // Sem vendedor, o produto não entra (o CPF sim).
      controller.scan('3*7890000000017');
      expect(noticeCode(), 'FA881');
      controller.scan('C11144477735');
      expect([noticeCode(), controller.cart.invoiceDocument], [null, '11144477735']);
      controller.scan('V99');
      expect(noticeCode(), 'FA880');
      controller.scan('V7');
      expect(noticeCode(), 'FA880');
      controller.scan('V42');
      await pumpEventQueue();
      controller.scan('C11144477700');
      expect([noticeCode(), controller.cart.invoiceDocument], ['FA902', '11144477735']);
      controller.scan('0*7890000000017');
      expect(noticeCode(), 'FA975');
      controller.scan('2*0000000000000');
      expect(noticeCode(), 'FA970');
      // A taxa de entrega só entra pela entrega.
      controller.scan('2*9');
      expect(noticeCode(), 'FA618');
      expect(controller.cart.isEmpty, isTrue);
    });

    test('imprime o cupom de conferência com os dados da central; erro da central vira aviso', () async {
      final asked = <(String, String, String)>[];
      Object? failure;
      database = seeded();
      addTearDown(database.close);
      final printer = FakePrinter();
      controller = PosController(
        database: database,
        auth: PosAuth(database: database, clock: () => synced),
        printer: () => printer,
        terminalNumber: () => 1,
        clock: () => synced,
        fetchSalePrint: (userId, saleId, print) async {
          asked.add((userId, saleId, print));
          if (failure != null) throw failure;
          return couponData();
        },
      );
      await controller.login('3', '2468');
      controller.openShift(0);
      expect(await controller.printCheckCoupon('019a0000-0000-7000-8000-0000000000f1', '1-000123'), isTrue);
      expect(asked.single, (operatorId, '019a0000-0000-7000-8000-0000000000f1', 'check-coupon'));
      final printed = printer.printed['1-000123-conferencia']!;
      expect(receiptTexts(printed), contains('CUPOM DE CONFERÊNCIA'));
      expect([for (final line in printed) if (line.barcode) line.text], contains('3*7890000000017'));
      failure = const ApiException('FA346');
      expect(await controller.printCheckCoupon('019a0000-0000-7000-8000-0000000000f1', '1-000123'), isFalse);
      expect(noticeCode(), 'FA346');
      failure = const ApiException('FA001');
      expect(await controller.printCheckCoupon('019a0000-0000-7000-8000-0000000000f1', '1-000123'), isFalse);
      expect(noticeCode(), 'FA984');
    });

    testWidgets('painel do vendedor: o V do leitor cai fora e o código lido com PIN vem preenchido', (tester) async {
      await tester.runAsync(() async {
        database = seeded(pinRequired: true);
        controller = build(database);
        await controller.login('3', '2468');
      });
      addTearDown(database.close);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SellerPanel(controller: controller, onIdentified: () {}))));
      EditableText field(String key) => tester.widget<EditableText>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(EditableText)));
      await tester.enterText(find.byKey(const Key('seller-code')), 'V42');
      expect(field('seller-code').controller.text, '42');

      await tester.enterText(find.byKey(const Key('seller-code')), '');
      controller.pendingSellerCode = '42';
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SellerPanel(key: UniqueKey(), controller: controller, onIdentified: () {}))));
      await tester.pump();
      expect(field('seller-code').controller.text, '42');
      expect(field('seller-pin').focusNode.hasFocus, isTrue);
      expect(controller.pendingSellerCode, isNull);
    });
  });
}
