import 'dart:convert';

import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/cart_snapshot.dart';
import 'package:farmaerp_pdv/pos/discount.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;
import 'caps_finders.dart';
import 'checkout_test.dart' as base;
import 'pos_test.dart' show FakePrinter, hashFor;

// Venda de pedido separado (P5): vai para a venda sem conferir de novo, travada (itens e dados que
// vieram preenchidos), e finaliza pela entrega. Separação concluída no caixa já lança na venda.
const order = '019a0000-0000-7000-8000-0000000000fe';
const separatorId = '019a0000-0000-7000-8000-0000000000c8';

Map<String, dynamic> separated({String fulfillment = 'delivery', String? note = 'Portão azul', String? phone = '41999990000'}) => {
  'id': order, 'code': 'F000031', 'card_number': null, 'seller_id': null, 'customer_id': null, 'total': 20, 'source': 'flow',
  'fulfillment': fulfillment, 'delivery_address': fulfillment == 'delivery' ? 'Rua A, 100' : null, 'prepaid': false,
  'contact_name': 'Joana', 'contact_phone': phone, 'customer_note': note, 'separated': true,
  'items': [{'line': 1, 'product_id': base.dipirona, 'quantity': 2, 'unit_price': 10, 'discount': 0, 'total': 20, 'release': null, 'zero_stock_release': null}],
};

void main() {
  late FakeApi api;
  late LocalDatabase database;
  late PosController controller;

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  setUp(() {
    api = FakeApi();
    database = base.seeded();
    database.applyPage(
      PullPage(format: 3, until: '11', items: [
        base.user(separatorId, 8, 'Separador', const ['sales.sell', 'pdv.separation', 'sales.discount_override'], const {'sale_discount': 50}),
      ]),
      now: base.synced,
    );
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => base.synced.add(const Duration(minutes: 5))),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      customers: CustomerService(api: api, database: database, accessToken: () async => 't'),
      findQuote: (key) => api.quote(accessToken: 't', key: key),
      separationCall: (path, body) => api.separation(accessToken: 't', path: path, body: body),
      clock: () => base.synced.add(const Duration(minutes: 5)),
    );
  });
  tearDown(() => database.close());

  String? code() => controller.notice?.reference.replaceFirst('Código ', '');

  Future<void> pulled([Map<String, dynamic>? data]) async {
    await controller.login('8', '2468');
    controller.openShift(0);
    api.quoteResponse['F000031'] = data ?? separated();
    expect(await controller.loadQuote('F000031'), isTrue);
  }

  test('pedido separado: sem conferir de novo, travado como entrega; o que veio vazio pode mudar', () async {
    await pulled(separated(note: null));
    final cart = controller.cart;
    expect([cart.locked, cart.checkout, controller.finishesByDelivery], [true, false, true]);
    expect(cart.lines.single.checkedMilli, isNull);
    expect(cart.lockedDelivery, {'address', 'contact', 'phone'});
    expect(controller.info, contains('Pedido separado: finalize pela entrega (F5).'));
    // Itens, cliente e entrega não mudam.
    controller.scan('7890000000024');
    expect(code(), 'FA900');
    controller.notice = null;
    controller.setQuantity(cart.lines.single, 3000);
    expect([code(), cart.lines.single.quantityMilli], ['FA900', 2000]);
    controller.notice = null;
    controller.remove(cart.lines.single);
    expect([code(), cart.lines.length], ['FA900', 1]);
    controller.notice = null;
    expect(controller.applyDiscount(cart.lines.single, 100), DiscountNeed.none);
    expect([code(), cart.lines.single.manualDiscountCents], ['FA900', 0]);
    controller.notice = null;
    controller.clearDelivery();
    expect([code(), cart.delivery != null], ['FA900', true]);
    // Endereço ou telefone do pedido não mudam; a observação, que veio vazia, muda.
    expect(controller.setDelivery(address: 'Rua das Flores, 10', contactName: 'Joana', phone: '41999990000'), isFalse);
    expect(code(), 'FA900');
    expect(controller.setDelivery(address: 'Rua A, 100', contactName: 'Joana', phone: '41988880000'), isFalse);
    expect(controller.setDelivery(address: 'Rua A, 100', contactName: 'Joana', phone: '(41) 99999-0000', note: 'Bloco B'), isTrue);
    expect(cart.delivery!.note, 'Bloco B');
    // Finaliza sem pedir conferência.
    controller.startPayment();
    expect(controller.paying, isTrue);
  });

  test('pedido separado de retirada: travado, sem entrega; não junta com outro orçamento', () async {
    await pulled(separated(fulfillment: 'pickup'));
    expect([controller.cart.locked, controller.cart.delivery, controller.finishesByDelivery, controller.canDeliver], [true, null, false, false]);
    expect(controller.info, contains('Pedido separado: itens travados.'));
    controller.returnQuote();
    api.quoteResponse['O1-000004'] = base.quoteData();
    expect(await controller.loadQuotes(['F000031', 'O1-000004']), isFalse);
    expect([code(), controller.cart.isEmpty], ['FA900', true]);
  });

  test('a trava continua depois de o caixa reabrir', () async {
    await pulled();
    final restored = Cart();
    restoreCartSnapshotForTest(controller.cart, restored, database);
    expect([restored.locked, restored.lockedDelivery], [true, {'address', 'contact', 'phone', 'note'}]);
  });

  testWidgets('tela: itens e leitura travados, F10 abre a entrega com os dados do pedido travados e "Finalizar"', (tester) async {
    await tester.runAsync(pulled);
    await tester.binding.setSurfaceSize(const Size(1500, 950));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await tester.pumpAndSettle();
    expect(findTextContaining('PEDIDO F000031 SEPARADO: ITENS TRAVADOS'), findsOneWidget);
    expect(tester.widget<IconButton>(find.byKey(const Key('more-0'))).onPressed, isNull);
    expect(tester.widget<IconButton>(find.byKey(const Key('remove-0'))).onPressed, isNull);
    expect(tester.widget<IconButton>(find.byKey(const Key('discount-0'))).onPressed, isNull);
    expect(findTextContaining('FINALIZAR ENTREGA (F5)'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('delivery-dialog')), findsOneWidget);
    expect(find.byKey(const Key('delivery-address-new')), findsNothing);
    expect(find.byKey(const Key('delivery-remove')), findsNothing);
    final contact = find.descendant(of: find.byKey(const Key('delivery-contact')), matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(contact).readOnly || !tester.widget<EditableText>(contact).focusNode.canRequestFocus, isTrue);
    expect(findTextContaining('FINALIZAR'), findsWidgets);
  });
}

/// Ida e volta pelo guardado do carrinho.
void restoreCartSnapshotForTest(Cart from, Cart to, LocalDatabase database) =>
    restoreCartSnapshot(jsonDecode(jsonEncode(cartSnapshot(from, paying: false))) as Map<String, dynamic>, to, database);
