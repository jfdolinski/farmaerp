import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/receiving.dart';

import 'fakes.dart';

// Suri Equipe: recebimento de notas pelo código de barras do DANFE, com os volumes no fim.

/// Chave de 44 números com o número da nota no lugar certo (a central é que confere o dígito).
String key(int number) => '412612${'11222333000181'}55001${'$number'.padLeft(9, '0')}1123456780';

const received = AppFailure('FA568', 'Esta nota já foi recebida.', 'Confira no DANFE se é a nota certa. O recebimento dela já está registrado.');

void main() {
  late FakeApi api;

  /// A "câmera" do teste: guarda a função de leitura para o teste chamar.
  void Function(String code)? scan;

  Future<void> open(WidgetTester tester) async {
    final controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      scanner: (context, onCode) {
        scan = onCode;
        return const Text('câmera de teste');
      },
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('home-receiving')));
    await tester.pumpAndSettle();
  }

  Future<void> read(WidgetTester tester, String code) async {
    scan!(code);
    await tester.pumpAndSettle();
  }

  setUp(() {
    api = FakeApi()..permissions = const ['purchases.receive'];
    scan = null;
  });

  test('a chave lida perde espaços e pontos', () {
    expect(cleanAccessKey(' 4126 1211.2223-33 '), '41261211222333');
  });

  testWidgets('o atalho só aparece para quem pode receber', (tester) async {
    api.permissions = const [];
    await open(tester);
    expect(find.byKey(const Key('home-receiving')), findsNothing);
  });

  testWidgets('várias notas do mesmo entregador: a câmera fica aberta, e os volumes são pedidos no fim', (tester) async {
    await enter(tester);
    expect(find.text('Filial: Loja Centro'), findsOneWidget);
    expect(find.byKey(const Key('receiving-finish')), findsNothing);
    await tester.tap(find.byKey(const Key('receiving-scan')));
    await tester.pumpAndSettle();
    expect(find.text('câmera de teste'), findsOneWidget);
    // Código que não é chave de nota (um EAN) é ignorado; a chave vem com ou sem espaços.
    await read(tester, '7891234567895');
    expect(api.checkedKeys, isEmpty);
    await read(tester, key(1002));
    await read(tester, key(1002)); // o mesmo quadro de novo
    await read(tester, key(1003).replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]} '));
    expect(api.checkedKeys.map((call) => call.accessKey), [key(1002), key(1003)]);
    expect(api.checkedKeys.first.branchId, 'branch-1');
    // A câmera continua aberta para a próxima nota.
    expect(find.text('câmera de teste'), findsOneWidget);
    expect(find.text('2 notas nesta entrega'), findsOneWidget);
    expect(find.text('Nota 1002 · série 1 · R\$ 150,50'), findsOneWidget);
    expect(find.text('Distribuidora Boa'), findsOneWidget);
    // Nota que o sistema ainda não tem: recebe e avisa que será buscada.
    expect(find.textContaining('ela será buscada na Sefaz'), findsOneWidget);
    // Volumes: só aceita de 1 a 9999.
    await tester.scrollUntilVisible(find.byKey(const Key('receiving-finish')), 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(find.byKey(const Key('receiving-finish')));
    await tester.pumpAndSettle();
    expect(find.text('Total de volumes das 2 notas lidas.'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('receiving-volumes-ok'))).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('receiving-volumes')), '0');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byKey(const Key('receiving-volumes-ok'))).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('receiving-volumes')), '7');
    await tester.pump();
    await tester.tap(find.byKey(const Key('receiving-volumes-ok')));
    await tester.pumpAndSettle();
    expect(api.receipts.single.accessKeys, [key(1002), key(1003)]);
    expect(api.receipts.single.volumes, 7);
    expect(api.receipts.single.branchId, 'branch-1');
    expect(find.text('Recebimento registrado na Loja Centro: 2 notas e 7 volumes.'), findsOneWidget);
    expect(find.byKey(const Key('receiving-count')), findsNothing);
    expect(find.text('câmera de teste'), findsNothing);
  });

  testWidgets('nota recusada pela central mostra o motivo e não entra na lista; a lida por engano sai', (tester) async {
    api.keyErrors[key(2001)] = received;
    await enter(tester);
    await tester.tap(find.byKey(const Key('receiving-scan')));
    await tester.pumpAndSettle();
    await read(tester, key(2001));
    expect(find.text('Esta nota já foi recebida.'), findsOneWidget);
    expect(find.textContaining('FA568'), findsOneWidget);
    expect(find.byKey(const Key('receiving-count')), findsNothing);
    await read(tester, key(2002));
    expect(find.text('Esta nota já foi recebida.'), findsNothing);
    expect(find.text('1 nota nesta entrega'), findsOneWidget);
    await tester.tap(find.byTooltip('Tirar da lista'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receiving-count')), findsNothing);
  });

  testWidgets('uma nota só, digitando a chave; a falha no registro mantém a lista e reenvia a mesma entrega', (tester) async {
    await enter(tester);
    await tester.tap(find.byKey(const Key('receiving-type')));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(const Key('receiving-key')));
    expect(field.keyboardType, TextInputType.number);
    await tester.enterText(find.byKey(const Key('receiving-key')), '1234');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byKey(const Key('receiving-key-ok'))).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('receiving-key')), key(3002));
    await tester.pump();
    await tester.tap(find.byKey(const Key('receiving-key-ok')));
    await tester.pumpAndSettle();
    expect(find.text('1 nota nesta entrega'), findsOneWidget);
    Future<void> finish(String volumes) async {
      await tester.scrollUntilVisible(find.byKey(const Key('receiving-finish')), 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(find.byKey(const Key('receiving-finish')));
      await tester.pumpAndSettle();
      expect(find.text('Total de volumes da nota lida.'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('receiving-volumes')), volumes);
      await tester.pump();
      await tester.tap(find.byKey(const Key('receiving-volumes-ok')));
      await tester.pumpAndSettle();
    }

    api.receiptError = AppFailure.unavailable;
    await finish('1');
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
    expect(find.text('1 nota nesta entrega'), findsOneWidget);
    api.receiptError = null;
    await finish('1');
    expect(find.text('Recebimento registrado na Loja Centro: 1 nota e 1 volume.'), findsOneWidget);
    // O reenvio usa a mesma identidade: a central não grava duas vezes.
    expect(api.receipts.map((receipt) => receipt.id).toSet(), hasLength(1));
  });

  testWidgets('com mais de uma filial a pessoa escolhe onde está; os últimos recebimentos aparecem', (tester) async {
    api.receiptHome = {
      'branches': [
        {'id': 'branch-1', 'name': 'Loja Centro'},
        {'id': 'branch-2', 'name': 'Loja Praia'},
      ],
      'recent': [
        {
          'id': 'r1', 'branchName': 'Loja Praia', 'receivedAt': '2026-12-05T14:00:00Z', 'volumes': 3,
          'invoices': [
            {'accessKey': key(4002), 'number': 4002, 'series': 1, 'emitterCnpj': '11222333000181', 'supplierName': 'Distribuidora Boa', 'invoiceId': 'i1', 'total': 90},
          ],
        },
      ],
    };
    await enter(tester);
    expect(find.byKey(const Key('receiving-branch')), findsOneWidget);
    expect(find.textContaining('Loja Praia'), findsWidgets);
    expect(find.text('1 nota · 3 volumes'), findsOneWidget);
    await tester.tap(find.byKey(const Key('receiving-branch')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Loja Praia').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('receiving-scan')));
    await tester.pumpAndSettle();
    await read(tester, key(4004));
    expect(api.checkedKeys.single.branchId, 'branch-2');
  });

  testWidgets('sem filial liberada ou sem conexão, a tela explica', (tester) async {
    api.receiptHome = {'branches': [], 'recent': []};
    await enter(tester);
    expect(find.byKey(const Key('receiving-no-branch')), findsOneWidget);
    api.receiptHomeError = AppFailure.unavailable;
    await enter(tester);
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
  });
}
