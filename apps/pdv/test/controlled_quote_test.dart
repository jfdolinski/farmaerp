import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/controlled.dart';
import 'package:farmaerp_pdv/pos/controlled_mark.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/product_info.dart';
import 'package:farmaerp_pdv/ui/pdv_report.dart';
import 'package:farmaerp_pdv/ui/pdv_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pos_test.dart' show FakePrinter, hashFor;

// Controlado em todas as finalizações: orçamento pede a receita, o caixa reaproveita a do orçamento
// enquanto ela vale, o autoatendimento pede como o caixa. E o ícone da linha (laranja/verde).

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const clerkId = '019a0000-0000-7000-8000-0000000000c1';
const pharmacistId = '019a0000-0000-7000-8000-0000000000f1';
const clonazepam = '019a0000-0000-7000-8000-000000000033';
const dipirona = '019a0000-0000-7000-8000-000000000073';
const batchClz = '019a0000-0000-7000-8000-000000000036';
const quoteId = '019a0000-0000-7000-8000-0000000000e1';

final synced = DateTime(2026, 11, 23, 12);
late String pin;

PullItem user(String id, int code, String name, List<String> permissions) => PullItem(type: 'user', id: id, data: {
  'code': code, 'name': name, 'is_admin': false, 'roles': const [], 'permissions': permissions, 'limits': const {}, 'pin_hash': pin,
});

PullItem product(String id, int code, String name, String? controlledClass, String barcode) => PullItem(
  type: 'product',
  id: id,
  data: {
    'code': code, 'name': name, 'status': 'active', 'price': 24.5, 'fraction_quantity': 1, 'batch_required': controlledClass != null,
    'controlled_class': controlledClass,
    'barcodes': [
      {'id': id.replaceFirst('7000', '7001'), 'code': barcode, 'is_primary': true, 'fraction_quantity': null},
    ],
    'taxes': const [],
  },
);

LocalDatabase seeded(String profile) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 3, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'last_sale_number': null,
        'last_quote_number': 3,
        'terminal_profile': profile,
        'quote_validity_days': 2,
        if (profile != 'quote') 'fixed_seller_id': operatorId,
      }),
      user(operatorId, 3, 'Operador Centro', const ['sales.sell', 'sales.quote']),
      user(clerkId, 6, 'Balconista Ana', const ['sales.quote', 'sales.sell']),
      user(pharmacistId, 7, 'Farmacêutica Ana', const ['sales.sell', 'controlled.dispense']),
      product(clonazepam, 4, 'Clonazepam 2 mg', 'B1', '7890000000055'),
      product(dipirona, 9, 'Dipirona 500 mg', null, '7890000000086'),
      const PullItem(type: 'stock', id: clonazepam, data: {
        'quantity': 3,
        'batches': [
          {'id': batchClz, 'number': 'CLZ01', 'expires_on': '2030-03-31', 'quantity': 3},
        ],
      }),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 10, 'batches': []}),
    ]),
    now: synced,
  );
  return database;
}

PrescriptionForm filled() => PrescriptionForm(
  type: PrescriptionType.notificationB,
  number: 'SP-123456',
  date: DateTime(2026, 11, 20),
  prescriberName: 'Dra. Fictícia',
  prescriberNumber: '123456',
  prescriberState: 'SP',
  buyerName: 'Comprador Fictício',
  buyerDocument: '123456789',
  buyerIssuer: 'SSP',
  buyerState: 'SP',
);

void main() {
  late LocalDatabase database;
  late DateTime now;
  late PosController controller;
  Map<String, dynamic>? quoteFound;

  setUpAll(() async {
    pin = await hashFor('2468');
  });

  PosController build(LocalDatabase db) => PosController(
    database: db,
    auth: PosAuth(database: db, clock: () => now),
    printer: FakePrinter.new,
    terminalNumber: () => 1,
    findQuote: (key) async => quoteFound!,
    clock: () => now,
  );

  setUp(() {
    now = synced.add(const Duration(minutes: 5));
    quoteFound = null;
  });
  tearDown(() => database.close());

  Future<bool> release() {
    final batch = controller.controlledBatches(controller.pendingControlled!.product).single;
    return controller.releaseControlledBatches(
      form: filled(),
      allocations: [(batch: batch, quantityMilli: 1000)],
    );
  }

  // Item do orçamento como a central devolve ao caixa (app.pdv_quote).
  Map<String, dynamic> quoteWith(List<Map<String, dynamic>> items) => {
    'id': quoteId, 'code': 'O1-000004', 'card_number': 20, 'seller_id': clerkId, 'customer_id': null,
    'source': 'pdv', 'separated': false, 'items': items,
  };

  group('terminal de orçamento', () {
    setUp(() {
      database = seeded('quote');
      controller = build(database);
    });

    test('finalizar pede a receita; depois dela o orçamento termina sozinho com a receita e o lote', () async {
      await controller.identifySeller('6');
      controller.scan('7890000000055');
      controller.scan('7890000000086');
      expect(await controller.finishQuote(cardNumber: 20), isFalse);
      expect(controller.pendingControlled?.product.id, clonazepam);
      expect(database.nextOutboxBatch().where((item) => item.kind == 'quote'), isEmpty);

      // Voltar sem lançar: o orçamento não sai.
      controller.cancelControlled();
      expect(controller.pendingControlled, isNull);
      await pumpEventQueue();
      expect(database.nextOutboxBatch().where((item) => item.kind == 'quote'), isEmpty);

      expect(await controller.finishQuote(cardNumber: 20), isFalse);
      expect(await release(), isTrue);
      await pumpEventQueue();
      expect(controller.cart.isEmpty, isTrue);
      expect(controller.info, 'Orçamento O1-000004 concluído na plaquinha 20.');
      final quote = database.nextOutboxBatch().singleWhere((item) => item.kind == 'quote');
      final items = (quote.payload['items'] as List).cast<Map<String, Object?>>();
      expect(items.first, containsPair('batch_id', batchClz));
      expect(items.first['controlled'], allOf(containsPair('status', 'complete'), containsPair('pharmacist_id', clerkId)));
      expect(items.last, allOf(containsPair('batch_id', null), containsPair('controlled', null)));
    });
  });

  group('caixa puxando o orçamento', () {
    late Map<String, dynamic> quotedRelease;

    setUp(() async {
      // A receita do orçamento, no formato que sobe (o mesmo da venda).
      final quoteDb = seeded('quote');
      database = quoteDb;
      controller = build(quoteDb);
      await controller.identifySeller('6');
      controller.scan('7890000000055');
      await controller.finishQuote(cardNumber: 20);
      await release();
      await pumpEventQueue();
      final payload = quoteDb.nextOutboxBatch().singleWhere((item) => item.kind == 'quote').payload;
      quotedRelease = ((payload['items'] as List).single as Map).cast<String, dynamic>()['controlled'] as Map<String, dynamic>;
      quoteDb.close();

      database = seeded('cashier');
      controller = build(database);
      await controller.login('3', '2468');
      controller.openShift(0);
    });

    Map<String, dynamic> item({String? batchId = batchClz, Map<String, dynamic>? controlled}) => {
      'line': 1, 'product_id': clonazepam, 'quantity': 1, 'unit_price': 24.5, 'discount': 0, 'total': 24.5,
      'release': null, 'zero_stock_release': null, 'batch_id': batchId, 'controlled': controlled ?? quotedRelease,
    };

    test('com a receita do orçamento no prazo e lote com saldo: não pede de novo', () async {
      quoteFound = quoteWith([item()]);
      expect(await controller.loadQuote('20'), isTrue);
      final line = controller.cart.lines.single;
      expect(line.controlled?.batch?.id, batchClz);
      expect(line.controlled?.pharmacistName, 'Balconista Ana');
      expect(line.controlled?.id, isNot(quotedRelease['id']));
      expect(controller.info, isNot(contains('lance de novo')));
      controller.scan('7890000000055'); // conferência do orçamento
      controller.startPayment();
      expect(controller.pendingControlled, isNull);
      expect(controller.paying, isTrue);
    });

    test('receita vencida: pede de novo e avisa', () async {
      now = DateTime(2026, 12, 25, 10);
      quoteFound = quoteWith([item()]);
      expect(await controller.loadQuote('20'), isTrue);
      expect(controller.cart.lines.single.controlled, isNull);
      expect(controller.info, contains('lance de novo: Clonazepam 2 mg'));
      controller.scan('7890000000055'); // conferência do orçamento
      controller.startPayment();
      expect(controller.pendingControlled?.product.id, clonazepam);
      expect(controller.paying, isFalse);
    });

    test('lote sem saldo (ou que não está no terminal): pede de novo', () async {
      quoteFound = quoteWith([item(batchId: '019a0000-0000-7000-8000-0000000000ff')]);
      expect(await controller.loadQuote('20'), isTrue);
      expect(controller.cart.lines.single.controlled, isNull);
      controller.scan('7890000000055'); // conferência do orçamento
      controller.startPayment();
      expect(controller.pendingControlled, isNotNull);
    });

    test('orçamento antigo, sem receita: pede no caixa como antes', () async {
      quoteFound = quoteWith([{...item(), 'batch_id': null, 'controlled': null}]);
      expect(await controller.loadQuote('20'), isTrue);
      expect(controller.info, isNot(contains('lance de novo')));
      controller.scan('7890000000055'); // conferência do orçamento
      controller.startPayment();
      expect(controller.pendingControlled, isNotNull);
    });
  });

  test('autoatendimento: pede a receita ao pagar, como o caixa', () async {
    database = seeded('self_service');
    controller = build(database);
    await controller.login('3', '2468');
    controller.openShift(0);
    controller.scan('7890000000055');
    controller.startPayment();
    expect(controller.screen, 'self_service');
    expect(controller.pendingControlled?.product.id, clonazepam);
    expect(controller.paying, isFalse);
  });

  group('ícone de controlado', () {
    test('cores e mensagens', () {
      const info = ControlledMark(controlledClass: 'B1');
      const missing = ControlledMark(controlledClass: 'B1', state: ControlledMarkState.missing);
      const pendingSngpc = ControlledMark(controlledClass: 'B1', state: ControlledMarkState.missing, sngpcPending: true);
      const ok = ControlledMark(controlledClass: 'antimicrobial', state: ControlledMarkState.ok);
      expect([info.color, missing.color, ok.color], [PdvColors.inkSoft, ControlledMark.orange, PdvColors.ok]);
      expect(info.message, 'Controlado (lista B1)');
      expect(missing.message, 'Controlado (lista B1): falta a receita');
      expect(pendingSngpc.message, contains('dados do SNGPC pendentes'));
      expect(ok.message, 'Antimicrobiano: receita e lote lançados');
      expect(ControlledMark.forSoldItem(null, sale: true, hasBatch: true), isNull);
      expect(ControlledMark.forSoldItem('B1', sale: true, hasBatch: true)!.state, ControlledMarkState.ok);
      expect(ControlledMark.forSoldItem('B1', sale: true, hasBatch: false)!.state, ControlledMarkState.missing);
      expect(ControlledMark.forSoldItem('B1', sale: false, hasBatch: false)!.state, ControlledMarkState.info);
    });

    testWidgets('na linha da venda: laranja sem receita, verde depois; produto comum sem ícone', (tester) async {
      database = seeded('cashier');
      controller = build(database);
      await tester.runAsync(() => controller.login('3', '2468'));
      controller.openShift(0);
      controller.scan('7890000000055');
      controller.scan('7890000000086');
      await tester.binding.setSurfaceSize(const Size(1400, 1000));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      Icon icon() => tester.widget<Icon>(
        find.descendant(of: find.byKey(const Key('controlled-mark-0')), matching: find.byType(Icon)),
      );
      ControlledBadgePainter badge() => tester
          .widgetList<CustomPaint>(find.descendant(of: find.byKey(const Key('controlled-mark-0')), matching: find.byType(CustomPaint)))
          .map((paint) => paint.foregroundPainter)
          .whereType<ControlledBadgePainter>()
          .single;
      expect(icon().color, ControlledMark.orange);
      expect(badge().ok, isFalse);
      expect(find.byKey(const Key('controlled-mark-1')), findsNothing);

      controller.startPayment();
      await tester.runAsync(release);
      await tester.pump();
      expect(icon().color, PdvColors.ok);
      expect(badge().ok, isTrue);
      expect(controller.cart.lines.first.controlled, isA<ControlledRelease>());
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('na busca de produto: ícone neutro só no controlado', (tester) async {
      database = seeded('cashier');
      controller = build(database);
      await tester.runAsync(() => controller.login('3', '2468'));
      controller.openShift(0);
      await tester.binding.setSurfaceSize(const Size(1400, 1000));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      controller.scan('mg');
      await tester.pump();
      expect(find.byKey(const Key('result-controlled-4')), findsOneWidget);
      expect(find.byKey(const Key('result-controlled-9')), findsNothing);
      final mark = tester.widget<ControlledMark>(find.byKey(const Key('result-controlled-4')));
      expect(mark.state, ControlledMarkState.info);
      await tester.binding.setSurfaceSize(null);
    });
  });

  group('ícone nas consultas', () {
    testWidgets('consulta de produto: ícone no título só do controlado', (tester) async {
      database = seeded('cashier');
      controller = build(database);
      await tester.binding.setSurfaceSize(const Size(1400, 1000));
      Future<void> open(String id) async {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showProductInfo(context, controller, database.saleProductById(id)!),
                child: const Text('abrir'),
              ),
            ),
          ),
        ));
        await tester.tap(find.text('abrir'));
        await tester.pumpAndSettle();
      }

      await open(clonazepam);
      expect(tester.widget<ControlledMark>(find.byKey(const Key('product-info-controlled'))).controlledClass, 'B1');
      await tester.tap(find.byKey(const Key('product-info-close')));
      await tester.pumpAndSettle();
      await open(dipirona);
      expect(find.byKey(const Key('product-info-controlled')), findsNothing);
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('tabelas (vendas, separação): ícone antes do nome pelo código do produto', (tester) async {
      database = seeded('cashier');
      expect(database.controlledClassByCode('4'), 'B1');
      expect(database.controlledClassByCode(9), isNull);
      expect(database.controlledClassByCode('999'), isNull);
      expect(database.controlledClassByCode(null), isNull);
      final rows = [['4', 'Clonazepam 2 mg'], ['9', 'Dipirona 500 mg']];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PdvTable(
            title: 'Itens',
            empty: 'Sem itens.',
            columns: const ['Código', 'Produto'],
            rows: rows,
            cellLeading: (row, column) => column != 1
                ? null
                : ControlledMark.forSoldItem(database.controlledClassByCode(rows[row][0]), sale: true, hasBatch: true,
                    key: Key('mark-${rows[row][0]}')),
          ),
        ),
      ));
      expect(find.byKey(const Key('mark-4')), findsOneWidget);
      expect(find.byKey(const Key('mark-9')), findsNothing);
    });
  });

  test('receita do orçamento: formato da venda de volta para a liberação', () {
    const batch = ControlledBatch(id: batchClz, number: 'CLZ01', expiresOn: '2030-03-31', availableMilli: 3000);
    final original = ControlledRelease.complete(
      form: filled(), batch: batch, pharmacist: (id: pharmacistId, name: 'Farmacêutica Ana'), today: DateTime(2026, 11, 23),
    );
    final json = original.toJson();
    final back = ControlledRelease.fromQuote(json, batch: batch, pharmacist: (id: pharmacistId, name: 'Farmacêutica Ana'), today: DateTime(2026, 11, 23))!;
    expect(back.toJson()..remove('id'), original.toJson()..remove('id'));
    expect(ControlledRelease.fromQuote(json, batch: null, pharmacist: (id: pharmacistId, name: 'x'), today: DateTime(2026, 11, 23)), isNull);
    expect(ControlledRelease.fromQuote(json, batch: batch, pharmacist: (id: pharmacistId, name: 'x'), today: DateTime(2027, 1, 23)), isNull);
    final pending = ControlledRelease.fromQuote(
      {'status': 'pending', 'pharmacist_id': pharmacistId, 'pending_reason': 'Sem lote no sistema'},
      batch: null, pharmacist: (id: pharmacistId, name: 'x'), today: DateTime(2026, 11, 23),
    );
    expect(pending?.isPending, isTrue);
  });
}
