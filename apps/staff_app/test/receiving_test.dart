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

  test('volumes das notas: soma as que informam e separa as sem volumes no XML das sem XML', () {
    final all = InvoiceVolumes.of([{'hasXml': true, 'volumes': 3}, {'hasXml': true, 'volumes': 2}]);
    expect(all.expected, 5);
    expect(all.complete, isTrue);
    expect(all.headline, 'As notas informam 5 volumes.');
    expect(all.warnings, isEmpty);
    expect(all.difference(5), isNull);
    expect(all.difference(4), 'Diferente das notas: faltam 1 (as notas dizem 5).');
    expect(all.difference(7), 'Diferente das notas: 2 a mais (as notas dizem 5).');
    final partial = InvoiceVolumes.of([{'hasXml': true, 'volumes': 1}, {'hasXml': true, 'volumes': null}, {'hasXml': false, 'volumes': null}]);
    expect(partial.headline, 'As notas informam 1 volume (só das notas que informam).');
    expect(partial.warnings, [
      '1 nota não traz os volumes no XML.',
      '1 nota ainda não tem o XML no sistema.',
      'Sem esse número não dá para comparar: conte os volumes com atenção.',
    ]);
    expect(partial.difference(9), isNull);
    final none = InvoiceVolumes.of([{'hasXml': true, 'volumes': 0}, {'hasXml': true}]);
    expect(none.headline, 'As notas não informam a quantidade de volumes.');
    expect(none.warnings.first, '2 notas não trazem os volumes no XML.');
    expect(invoiceVolumesText({'hasXml': true, 'volumes': 1}), ' · 1 volume');
    expect(invoiceVolumesText({'hasXml': true, 'volumes': null}), ' · sem volumes no XML');
    expect(invoiceVolumesText({'hasXml': false}), '');
  });

  testWidgets('mostra os volumes das notas antes de pedir os da entrega e avisa a diferença', (tester) async {
    api.keyVolumes[key(4002)] = 3;
    api.keyVolumes[key(4004)] = 2;
    await enter(tester);
    await tester.tap(find.byKey(const Key('receiving-scan')));
    await tester.pumpAndSettle();
    await read(tester, key(4002));
    await read(tester, key(4004));
    expect(find.text('Distribuidora Boa · 3 volumes'), findsOneWidget);
    // Antes de informar: o total das notas já aparece na lista.
    await tester.scrollUntilVisible(find.byKey(const Key('receiving-finish')), 200, scrollable: find.byType(Scrollable).first);
    expect(find.descendant(of: find.byKey(const Key('receiving-expected')), matching: find.text('As notas informam 5 volumes.')), findsOneWidget);
    await tester.tap(find.byKey(const Key('receiving-finish')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const Key('receiving-volumes-expected')), matching: find.text('As notas informam 5 volumes.')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('receiving-volumes')), '5');
    await tester.pump();
    expect(find.byKey(const Key('receiving-volumes-match')), findsOneWidget);
    expect(find.text('Registrar'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('receiving-volumes')), '4');
    await tester.pump();
    expect(find.textContaining('Diferente das notas: faltam 1 (as notas dizem 5).'), findsOneWidget);
    // A diferença avisa, mas não impede: o recebedor registra o que chegou.
    await tester.tap(find.text('Registrar assim mesmo'));
    await tester.pumpAndSettle();
    expect(api.receipts.single.volumes, 4);
  });

  testWidgets('nota sem volumes no XML ou sem XML: avisa o recebedor e não compara', (tester) async {
    api.keyVolumes[key(5002)] = 3;
    api.keyVolumes[key(5004)] = null;
    await enter(tester);
    await tester.tap(find.byKey(const Key('receiving-scan')));
    await tester.pumpAndSettle();
    await read(tester, key(5002));
    await read(tester, key(5004));
    await read(tester, key(5005));
    expect(find.text('Distribuidora Boa · sem volumes no XML'), findsOneWidget);
    await tester.scrollUntilVisible(find.byKey(const Key('receiving-finish')), 200, scrollable: find.byType(Scrollable).first);
    final notice = find.byKey(const Key('receiving-expected'));
    expect(find.descendant(of: notice, matching: find.text('As notas informam 3 volumes (só das notas que informam).')), findsOneWidget);
    expect(find.descendant(of: notice, matching: find.text('1 nota não traz os volumes no XML.')), findsOneWidget);
    expect(find.descendant(of: notice, matching: find.text('1 nota ainda não tem o XML no sistema.')), findsOneWidget);
    await tester.tap(find.byKey(const Key('receiving-finish')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const Key('receiving-volumes-expected')), matching: find.textContaining('conte os volumes com atenção')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('receiving-volumes')), '9');
    await tester.pump();
    expect(find.byKey(const Key('receiving-volumes-difference')), findsNothing);
    expect(find.text('Registrar'), findsOneWidget);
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
