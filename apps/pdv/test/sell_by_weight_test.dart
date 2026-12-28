import 'dart:io';

import 'package:farmaerp_pdv/display/sale_state.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/product_images.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/separation_work.dart';
import 'package:farmaerp_pdv/pos/weight_dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'caps_finders.dart';
import 'discounts_test.dart' show branchId, dipirona, operatorId, product, rule;
import 'pos_test.dart' show FakePrinter, hashFor;

// Venda por peso: o peso digitado no lançamento (caixa, autoatendimento e orçamento), a tela de escolha
// com a imagem do Catálogo, a confirmação do responsável no autoatendimento e a conferência.

const maca = '019a0000-0000-7000-8000-0000000000e1';
const banana = '019a0000-0000-7000-8000-0000000000e2';
const cenoura = '019a0000-0000-7000-8000-0000000000e3';
const granola = '019a0000-0000-7000-8000-0000000000e4';
const bossId = '019a0000-0000-7000-8000-0000000000a2';
const imageId = '019a0000-0000-7000-8000-0000000000f1';
final now = DateTime.utc(2026, 12, 28, 13);
late String pin;

PullItem weighed(String id, int code, String name, String barcode, num price, {String? subcategory, String? image, num? fraction, String? controlled}) {
  final item = product(id, code, name, barcode, price, {'id': id, 'sold_by_weight': true});
  final barcodes = [{'id': '${id.substring(0, 33)}${code}9', 'code': barcode, 'is_primary': true, 'fraction_quantity': fraction}];
  final data = {...item.data!, 'barcodes': barcodes, 'unit': 'KG', 'sold_by_weight': true, 'subcategory': subcategory, 'image_id': image, 'controlled_class': controlled};
  return PullItem(type: 'product', id: id, data: data);
}

LocalDatabase seeded(String profile, {bool byWeight = true, List<String> permissions = const [], List<Map<String, dynamic>> rules = const [], num stock = 50}) {
  final database = LocalDatabase.inMemory();
  PullItem user(String id, int code, String name, List<String> permissions) => PullItem(type: 'user', id: id, data: {
    'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': permissions,
    'limits': const <String, Object?>{}, 'pin_hash': pin,
  });
  database.applyPage(
    PullPage(format: 4, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'fixed_seller_id': operatorId,
        'terminal_profile': profile,
      }),
      user(operatorId, 3, 'Operador Centro', ['sales.sell', ...permissions]),
      user(bossId, 22, 'Chefe', const [
        'sales.sell', 'sales.zero_stock_release', 'pdv.sale_item_reduce', 'pdv.self_service_item_weigh', 'pdv.self_service_item_reduce',
      ]),
      product(dipirona, 1, 'Dipirona 500 mg', '7890000000017', 10, {'id': dipirona}),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
      if (byWeight) ...[
        weighed(maca, 11, 'Maçã Gala', '7890000000116', 40, subcategory: 'Frutas', image: imageId, fraction: 10),
        weighed(banana, 12, 'Banana Prata', '7890000000123', 8.99, subcategory: 'Frutas'),
        weighed(cenoura, 13, 'Cenoura', '7890000000130', 6, subcategory: 'Legumes'),
        weighed(granola, 14, 'Granola', '7890000000147', 30),
        for (final id in [maca, banana, cenoura, granola]) PullItem(type: 'stock', id: id, data: {'quantity': stock, 'batches': const []}),
      ],
      for (final item in rules) PullItem(type: 'discount_rule', id: item['id'] as String, data: item),
    ]),
    now: now,
  );
  return database;
}

void main() {
  late LocalDatabase database;
  late PosController controller;

  setUpAll(() async => pin = await hashFor('2468'));

  Future<void> start(String profile, {bool byWeight = true, List<String> permissions = const [], List<Map<String, dynamic>> rules = const [], num stock = 50}) async {
    database = seeded(profile, byWeight: byWeight, permissions: permissions, rules: rules, stock: stock);
    addTearDown(database.close);
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      clock: () => now,
    );
    if (profile != 'quote') {
      await controller.login('3', '2468');
      controller.openShift(0);
    }
  }

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
  List<int> weights() => [for (final line in controller.cart.lines) line.quantityMilli];
  List<Map<String, dynamic>> changes() =>
      database.nextOutboxBatch().where((item) => item.kind == 'item_change').map((item) => item.payload).toList();

  Future<void> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1366, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String digits) async {
    await tester.enterText(find.byKey(const Key('weight-field')), digits);
    await tester.pump();
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
  }

  Future<void> release(WidgetTester tester, String code) async {
    await tester.enterText(find.byKey(const Key('release-code')), code);
    await tester.enterText(find.byKey(const Key('release-pin')), '2468');
    await tester.tap(find.byKey(const Key('release-confirm')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pumpAndSettle();
  }

  test('o peso entra da direita para a esquerda, em gramas, até 99,999 kg', () {
    const formatter = WeightInputFormatter();
    String typed(String text, {String old = ''}) =>
        formatter.formatEditUpdate(TextEditingValue(text: old), TextEditingValue(text: text)).text;
    expect([typed('3'), typed('0,0035'), typed('0,0350'), typed('1250')], ['0,003', '0,035', '0,350', '1,250']);
    expect([typed(''), typed('0,00'), typed('99,9991', old: '99,999')], ['', '', '99,999']);
  });

  test('cada pesagem é um item; o código de caixa não multiplica o peso; preço pelo quilo', () async {
    await start('cashier');
    controller.scan('7890000000116');
    expect([controller.cart.isEmpty, controller.pendingWeight?.product.id], [true, maca]);
    controller.confirmWeight(350);
    controller.scan('11');
    controller.confirmWeight(350);
    expect(weights(), [350, 350]);
    expect(controller.cart.lines.first.totalCents, 1400);
    expect(controller.cart.lines.first.quantityText, '0,350 kg');
    // Produto por unidade segue somando.
    controller..scan('7890000000017')..scan('7890000000017');
    expect(weights(), [350, 350, 2000]);
    // Desistir não lança nada.
    controller.scan('11');
    controller.cancelWeight();
    expect([controller.cart.lines.length, controller.pendingWeight], [3, null]);
  });

  test('peso junto do código entra direto no caixa e no orçamento; no autoatendimento espera o responsável', () async {
    for (final profile in ['cashier', 'quote']) {
      await start(profile);
      controller.scan('0,35*7890000000116');
      expect([weights(), controller.pendingWeight], [[350], null], reason: profile);
      expect(changes(), isEmpty);
    }
    await start('self_service');
    controller.scan('0,35*7890000000116');
    expect([controller.cart.isEmpty, controller.pendingWeight?.suggestedMilli], [true, 350]);
    controller.confirmWeight(350);
    expect([noticeCode(), controller.cart.isEmpty], ['FA757', true]);
  });

  test('desconto fixo vale no peso; por quantidade, não', () async {
    await start('cashier', rules: [
      rule('019b0000-0000-7000-8000-000000000001', 'Fixo 10%', {'percent': 10, 'level': 'product', 'target_id': maca}),
      rule('019b0000-0000-7000-8000-000000000002', 'Leve 3', {
        'kind': 'buy_x_pay_y', 'buy_quantity': 3, 'pay_quantity': 2, 'level': 'product', 'target_id': banana, 'stacking': 'exclusive'}),
    ]);
    controller.scan('1*11');
    controller.scan('3*12');
    expect([for (final line in controller.cart.lines) line.discountCents], [400, 0]);
    expect(controller.quantityOffer, isNull);
  });

  test('estoque negativo: a liberação mantém o peso', () async {
    await start('cashier', stock: 0);
    controller.scan('0,35*11');
    expect(controller.pendingZeroStock?.quantityMilli, 350);
    await controller.approveZeroStock('22', '2468');
    expect(weights(), [350]);
  });

  test('conferência: cada leitura confirma um pacote; peso diferente avisa', () async {
    await start('cashier');
    controller..scan('0,35*11')..scan('0,5*11');
    controller.cart.checkout = true;
    for (final line in controller.cart.lines) {
      line.checkedMilli = 0;
    }
    expect(controller.cart.checkoutProgress, (checked: 0, expected: 2000));
    controller.scan('0,4*11');
    expect(noticeCode(), 'FA446');
    controller.scan('0,5*11');
    expect([for (final line in controller.cart.lines) line.uncheckedMilli], [350, 0]);
    expect(controller.info, 'Conferido: Maçã Gala (0,500 kg).');
    controller.scan('11');
    expect(controller.cart.checkoutPending, isEmpty);
    expect(controller.cart.checkoutProgress, (checked: 2000, expected: 2000));
    controller.scan('11');
    expect(noticeCode(), 'FA712');
    // Pesado de novo, o pacote continua conferido.
    controller.setQuantity(controller.cart.lines.first, 400);
    expect(controller.cart.checkoutPending, isEmpty);
    // Pela tela de escolha, vale como a leitura.
    controller.cart.lines.first.checkedMilli = 0;
    controller.pick(database.saleProductById(maca)!);
    expect([controller.pendingWeight, controller.cart.checkoutPending.length], [null, 0]);
  });

  test('cupom, orçamento impresso e tela do cliente mostram o peso com três casas', () async {
    await start('cashier');
    controller..scan('0,35*11')..scan('1*13');
    final lines = receiptTexts(buildReceipt(
      fiscal: database.fiscal, saleCode: '1', soldAt: now, operatorName: 'Op', cart: controller.cart, terminalNumber: 1,
    ));
    expect(lines.where((line) => line.contains('0,350 kg') && line.contains('40,00') && line.contains('14,00')), hasLength(1));
    expect(lines.where((line) => line.contains('1,000 kg')), hasLength(1));
    final shown = displayStateOf(controller).items;
    expect([shown.first.byWeight, shown.first.toJson()['weight']], [true, true]);
  });

  test('venda concluída: o peso sobe para a central e volta pela devolução com o peso digitado', () async {
    await start('cashier');
    controller..scan('0,35*11')..scan('0,5*11');
    controller.startPayment();
    controller.addPayment(Payment(method: PaymentMethod.pix, amountCents: controller.cart.totalCents));
    await controller.finish();
    expect(controller.notice, isNull);
    final sale = database.nextOutboxBatch().lastWhere((item) => item.kind == 'sale').payload;
    expect([for (final item in (sale['items'] as List).cast<Map<String, dynamic>>()) [item['product_id'], item['quantity'], item['unit_price'], item['total']]], [
      [maca, 0.35, 40.0, 14.0],
      [maca, 0.5, 40.0, 20.0],
    ]);
    final code = controller.lastSale!.code;
    final found = (await controller.findSaleForReturn(code))!;
    final item = ((found['items'] as List).first as Map).cast<String, dynamic>();
    expect(item['quantity'], 0.35);
    expect(controller.soldByWeight(item['product_code']), isTrue);
    final lines = receiptTexts(buildReturnReceipt(
      fiscal: database.fiscal, code: 'D1', saleCode: code, items: [(name: 'Maçã', quantityMilli: 350, byWeight: true, amountCents: 1400)],
      totalCents: 1400, destination: 'cash', reason: 'x', operatorName: 'Op', at: now, terminalNumber: 1,
    ));
    expect(lines.any((line) => line.startsWith('  0,350 kg')), isTrue);
  });

  test('venda em andamento guardada volta com as duas pesagens', () async {
    await start('cashier');
    controller..scan('0,35*11')..scan('0,35*11');
    final again = PosController(
      database: database, auth: PosAuth(database: database, clock: () => now), printer: FakePrinter.new, terminalNumber: () => 1, clock: () => now,
    );
    expect([for (final line in again.cart.lines) (line.quantityMilli, line.product.soldByWeight)], [(350, true), (350, true)]);
  });

  test('autoatendimento sem estoque: a confirmação do peso só é registrada quando o item entra', () async {
    await start('self_service', stock: 0);
    Future<void> weigh() async {
      controller.scan('11');
      controller.confirmWeight(350, releasedBy: await controller.authorizeItemChange(ItemChange.weigh, '22', '2468'));
    }
    await weigh();
    expect([controller.pendingZeroStock?.quantityMilli, changes().length], [350, 0]);
    controller.cancelZeroStock();
    expect(changes(), isEmpty);
    await weigh();
    await controller.approveZeroStock('22', '2468');
    expect([weights(), changes().single['action']], [[350], 'weigh']);
  });

  test('imagem: pede à central com a chave do terminal; 404 é imagem que não existe mais', () async {
    late http.Request seen;
    var status = 200;
    final download = httpProductImages('https://api.test', client: MockClient((request) async {
      seen = request;
      return http.Response.bytes([1, 2], status);
    }));
    expect(await download('chave', imageId), [1, 2]);
    expect([seen.method, seen.url.toString(), seen.headers['authorization']], ['GET', 'https://api.test/terminals/product-images/$imageId', 'Bearer chave']);
    status = 404;
    expect(await download('chave', imageId), isNull);
    status = 500;
    await expectLater(download('chave', imageId), throwsA(isA<HttpException>()));
  });

  test('separação: quem separa pesa; o peso digitado é o que vai no pedido', () async {
    await start('cashier');
    SeparationWork work({bool prepaid = false}) => SeparationWork.fromDetail({
      'prepaid': prepaid,
      'items': [{'product_id': maca, 'product_code': 11, 'name': 'Maçã Gala', 'quantity': 0.5}],
    }, clock: () => now, byWeight: (id) => database.saleProductById(id)!.soldByWeight);
    final apple = database.saleProductById(maca)!;
    final free = work();
    expect(free.progress, (checked: 0, expected: 1000));
    expect(free.weigh(apple, 520), isNull);
    expect([free.lines.single.quantityMilli, free.complete, free.progress.checked], [520, true, 1000]);
    expect((free.payload()['items'] as List).single, {'product_id': maca, 'quantity': '0.520'});
    expect(free.weigh(database.saleProductById(banana)!, 300), isNull);
    expect(free.lines.last.added, isTrue);
    // Pedido já pago: não passa do que foi pedido.
    expect(work(prepaid: true).weigh(apple, 520), 'FA717');
    expect(work(prepaid: true).weigh(apple, 480), isNull);
  });

  test('imagens: guarda só as que os produtos usam, confere o arquivo e tenta de novo depois', () async {
    final directory = Directory.systemTemp.createTempSync('produtos-imagens');
    addTearDown(() => directory.deleteSync(recursive: true));
    const broken = '019a0000-0000-7000-8000-0000000000f2';
    const gone = '019a0000-0000-7000-8000-0000000000f3';
    final webp = Uint8List.fromList([...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WEBP'.codeUnits]);
    final asked = <String>[];
    var offline = true;
    final store = ProductImageStore(directory: directory, download: (_, id) async {
      asked.add(id);
      if (offline) throw const SocketException('sem internet');
      return switch (id) { gone => null, broken => Uint8List.fromList('erro na central'.codeUnits), _ => webp };
    });
    await store.refresh('t', {imageId, broken, gone});
    expect([asked.length, store.file(imageId)], [1, null]);
    offline = false;
    await store.refresh('t', {imageId, broken, gone});
    expect(store.file(imageId)!.readAsBytesSync(), webp);
    expect([store.file(broken), store.file(gone), store.file('../fora')], [null, null, null]);
    asked.clear();
    await store.refresh('t', {imageId, broken, gone});
    expect(asked, isEmpty);
    await store.refresh('t', const {});
    expect(directory.listSync(), isEmpty);
  });

  test('no banco local: subcategoria, imagem e controlado fora da venda por peso', () async {
    await start('cashier');
    expect([for (final item in database.weightProducts) (item.product.code, item.subcategory, item.imageId)],
        [(14, null, null), (12, 'Frutas', null), (11, 'Frutas', imageId), (13, 'Legumes', null)]);
    expect(database.weightImageIds, {imageId});
    database.applyPage(PullPage(format: 4, until: '11', items: [
      weighed(maca, 11, 'Maçã Gala', '7890000000116', 40, controlled: 'C1'),
    ]), now: now);
    expect(database.saleProductById(maca)!.soldByWeight, isFalse);
    expect(database.weightImageIds, isEmpty);
  });

  for (final profile in ['cashier', 'self_service', 'quote']) {
    testWidgets('o botão só aparece com produto por peso ($profile)', (tester) async {
      await tester.runAsync(() => start(profile, byWeight: false));
      await open(tester);
      expect(find.byKey(const Key('weight-open')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() => start(profile));
      await open(tester);
      expect(find.byKey(const Key('weight-open')), findsOneWidget);
    });
  }

  testWidgets('caixa: ler o código abre a janela, com o valor na hora; Enter lança e Esc desiste', (tester) async {
    await tester.runAsync(() => start('cashier'));
    await open(tester);
    await tester.enterText(find.byKey(const Key('scan-field')), '7890000000116');
    await submit(tester);
    expect(find.byKey(const Key('weight-dialog')), findsOneWidget);
    // Sem peso, avisa.
    await tester.tap(find.byKey(const Key('weight-confirm')));
    await tester.pump();
    expect(findText('Digite o peso do produto.'), findsOneWidget);
    await type(tester, '350');
    expect(findText('R\$ 14,00'), findsOneWidget);
    await submit(tester);
    expect(find.byKey(const Key('weight-dialog')), findsNothing);
    expect(weights(), [350]);
    expect(find.textContaining('0,350', findRichText: true), findsWidgets);
    expect(find.byKey(const Key('less-0')), findsNothing);
    // O cursor volta para o campo do código.
    expect(tester.widget<EditableText>(find.descendant(of: find.byKey(const Key('scan-field')), matching: find.byType(EditableText))).focusNode.hasFocus, isTrue);
    controller.scan('11');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect([weights(), controller.pendingWeight], [[350], null]);
  });

  testWidgets('tela de escolha: uma página por subcategoria, sem subcategoria por último; o produto pede o peso', (tester) async {
    await tester.runAsync(() => start('quote'));
    await open(tester);
    await tester.tap(find.byKey(const Key('weight-open')));
    await tester.pumpAndSettle();
    expect([for (final chip in tester.widgetList<ChoiceChip>(find.byType(ChoiceChip))) (chip.key! as ValueKey<String>).value],
        ['weight-page-Frutas', 'weight-page-Legumes', 'weight-page-Outros']);
    expect(find.byKey(const Key('weight-product-11')), findsOneWidget);
    expect(find.byKey(const Key('weight-product-13')), findsNothing);
    await tester.tap(find.byKey(const Key('weight-page-Legumes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('weight-product-11')), findsNothing);
    await tester.tap(find.byKey(const Key('weight-product-13')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('weight-products')), findsNothing);
    await type(tester, '1250');
    await submit(tester);
    expect(weights(), [1250]);
    // Volta na página em que estava.
    await tester.tap(find.byKey(const Key('weight-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('weight-product-13')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('autoatendimento: o responsável confirma o peso, no lançamento e para aumentar', (tester) async {
    await tester.runAsync(() => start('self_service'));
    await open(tester);
    controller.scan('11');
    await tester.pumpAndSettle();
    await type(tester, '350');
    await submit(tester);
    expect(find.byKey(const Key('release-code')), findsOneWidget);
    // Quem não tem a permissão não confirma.
    await release(tester, '3');
    expect(controller.cart.isEmpty, isTrue);
    await release(tester, '22');
    expect(weights(), [350]);
    expect(changes().single, {
      'id': changes().single['id'], 'screen': 'self_service', 'action': 'weigh', 'product_id': maca, 'previous_quantity': 0.0,
      'quantity': 0.35, 'amount': 14.0, 'user_id': operatorId, 'authorized_by': bossId, 'changed_at': now.toIso8601String(),
    });
    controller.setQuantity(controller.cart.lines.single, 500);
    expect([noticeCode(), weights()], ['FA757', [350]]);
    await tester.tap(find.byKey(const Key('weight-0')));
    await tester.pumpAndSettle();
    await type(tester, '500');
    await submit(tester);
    await release(tester, '22');
    expect(weights(), [500]);
    expect(changes().last, allOf(containsPair('action', 'weigh'), containsPair('previous_quantity', 0.35), containsPair('amount', 6.0)));
    // Desistir da confirmação não lança.
    controller.scan('11');
    await tester.pumpAndSettle();
    await type(tester, '200');
    await submit(tester);
    await tester.tap(find.byKey(const Key('release-back')));
    await tester.pumpAndSettle();
    expect([weights(), controller.pendingWeight], [[500], null]);
  });

  testWidgets('caixa: diminuir o peso segue a permissão de diminuir; aumentar é livre', (tester) async {
    await tester.runAsync(() => start('cashier'));
    await open(tester);
    controller.scan('0,35*11');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('weight-0')));
    await tester.pumpAndSettle();
    await type(tester, '400');
    await submit(tester);
    expect(weights(), [400]);
    await tester.tap(find.byKey(const Key('weight-0')));
    await tester.pumpAndSettle();
    await type(tester, '300');
    await submit(tester);
    expect(find.byKey(const Key('release-code')), findsOneWidget);
    await release(tester, '22');
    expect(weights(), [300]);
    expect(changes().single, allOf(containsPair('action', 'reduce'), containsPair('previous_quantity', 0.4), containsPair('quantity', 0.3)));
  });
}
