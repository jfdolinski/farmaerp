import 'dart:io';
import 'dart:typed_data';

import 'package:farmaerp_pdv/core/secret_store.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/danfe_printer.dart';
import 'package:farmaerp_pdv/pos/pdv_home.dart';
import 'package:farmaerp_pdv/pos/print_server_introduction.dart';
import 'package:farmaerp_pdv/pos/print_share_locator.dart';
import 'package:farmaerp_pdv/pos/print_share_setup.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/shared_printer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:print_share/print_share.dart';

class _Store implements SecretStore {
  final values = <String, String>{};
  @override
  String kind = 'system';
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// Suri Impressão de mentira: uma térmica e uma A4; guarda o que chegou.
class _Host implements PrintShareHost {
  final keys = <String, String>{};
  final jobs = <(String, JobType, int)>[];
  @override
  String pairingCode = '123456';
  @override
  String get name => 'BALCAO';
  @override
  String get version => '0.1.0';
  @override
  List<SharedPrinter> printers = const [
    SharedPrinter(id: 't1', name: 'Térmica do balcão', kind: PrinterKind.thermal),
    SharedPrinter(id: 'a1', name: 'HP do escritório', kind: PrinterKind.a4),
  ];
  ({String id, String tokenHash})? identity = (id: 'id-1', tokenHash: 'resumo');
  @override
  Future<({String id, String tokenHash})?> introduce() async => identity;
  @override
  String? secretOf(String keyId) => keys[keyId];
  @override
  Future<void> addKey(PrintKey key, String terminalName) async => keys[key.id] = key.secret;
  @override
  Future<QueueJob?> print(SharedPrinter printer, JobType type, Uint8List data, String keyId) async {
    jobs.add((printer.id, type, data.length));
    return null;
  }
}

/// PDF de reserva: só conta.
class _Pdf implements ReceiptPrinter {
  final saved = <String>[];
  @override
  String get description => 'PDF';
  @override
  Future<void> print(String saleCode, List<ReceiptLine> lines) async => saved.add(saleCode);
}

/// O flutter_test troca a rede por uma falsa; o servidor aqui é de verdade, na própria máquina.
class _RealNetwork extends HttpOverrides {}

/// Cliente falso para a janela (os testes de tela não usam a rede).
class _FakeClient extends PrintShareClient {
  _FakeClient(this.host_, this.code, this.calls) : super(host: host_);
  final String host_;
  final String code;
  final List<String> calls;
  @override
  Future<({String name, String version})> info() async => (name: 'BALCAO', version: '0.1.0');
  @override
  Future<PrintKey> pair(String code, String terminalName) async {
    calls.add('pair $code $terminalName');
    if (code != this.code) throw const PrintShareException(PrintShareError.wrongCode);
    return const PrintKey(id: 'k1', secret: 'segredo');
  }

  @override
  Future<List<SharedPrinter>> printers() async => const [
    SharedPrinter(id: 't1', name: 'Térmica do balcão', kind: PrinterKind.thermal),
    SharedPrinter(id: 'a1', name: 'HP do escritório', kind: PrinterKind.a4),
  ];
}

void main() {
  test('endereço: com ou sem porta; o resto não serve', () {
    expect(parsePrintShareAddress(' 192.168.0.20 '), (host: '192.168.0.20', port: printSharePort));
    expect(parsePrintShareAddress('192.168.0.20:9000'), (host: '192.168.0.20', port: 9000));
    expect(parsePrintShareAddress('http://x'), isNull);
    expect(parsePrintShareAddress(''), isNull);
  });

  group('pela rede, com o servidor de verdade', () {
    late _Host host;
    late PrintShareServer server;
    late _Store store;
    late LocalDatabase database;
    late Directory folder;
    late PrintShareLocator locator;
    late List<String> hosts;
    var searches = 0;
    var now = DateTime(2026, 12, 28, 10);

    setUp(() async {
      HttpOverrides.global = _RealNetwork();
      host = _Host();
      server = PrintShareServer(host);
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      store = _Store();
      database = LocalDatabase.inMemory();
      hosts = [];
      searches = 0;
      now = DateTime(2026, 12, 28, 10);
      locator = PrintShareLocator(
        database: database,
        secrets: store,
        clock: () => now,
        search: (settings, proves) async {
          searches += 1;
          return (await sweepPrintServers(hosts, settings.port, (host) async => await proves(host) ? host : null, first: true)).firstOrNull;
        },
      );
      folder = await Directory.systemTemp.createTemp('pdv-share-');
      final key = await PrintShareClient(host: '127.0.0.1', port: server.port!).pair('123456', 'PDV 2');
      await store.write(printShareSecretKey, key.secret);
      PrintShareSettings(host: '127.0.0.1', port: server.port!, keyId: key.id, server: 'BALCAO', thermalId: 't1', thermalName: 'Térmica do balcão', a4Id: 'a1', a4Name: 'HP')
          .write(database);
    });
    tearDown(() async {
      await server.stop();
      HttpOverrides.global = null;
      database.close();
      await folder.delete(recursive: true);
    });

    test('comprovante vai para a térmica do servidor; a largura é a da térmica', () async {
      database.setSetting(printerSetting, sharedPrinterValue);
      database.setSetting(printerColumnsSetting, '42');
      applyReceiptWidth(database);
      expect(receiptPrinterWidth, 42);
      expect(receiptWidth, 40); // dentro da borda
      setReceiptWidth(48);
      final printer = configuredPrinter(database, folder, locator: locator);
      expect(printer, isA<SharedReceiptPrinter>());
      expect(printer.description, 'Térmica do balcão (servidor BALCAO)');
      await printer.print('V1', [const ReceiptLine('Teste')]);
      expect(host.jobs.single.$1, 't1');
      expect(host.jobs.single.$2, JobType.escpos);
    });

    test('apresenta o servidor à central: de meia em meia hora, de novo quando falha e quando o pareamento muda', () async {
      final sent = <PrintServerIdentity>[];
      now = DateTime(2026, 12, 24, 10);
      Object? failure;
      final introduction = PrintServerIntroduction(
        database: database,
        locator: locator,
        clock: () => now,
        send: (identity) async {
          if (failure case final error?) throw error;
          sent.add(identity);
        },
      );
      await introduction.tick();
      await introduction.tick();
      expect(sent, hasLength(1));
      expect((sent.single.id, sent.single.tokenHash, sent.single.name, sent.single.version), ('id-1', 'resumo', 'BALCAO', '0.1.0'));
      now = now.add(const Duration(minutes: 31));
      failure = StateError('sem internet');
      await expectLater(introduction.tick(), throwsStateError);
      failure = null;
      await introduction.tick();
      expect(sent, hasLength(1));
      now = now.add(const Duration(minutes: 6));
      await introduction.tick();
      expect(sent, hasLength(2));

      final key = await PrintShareClient(host: '127.0.0.1', port: server.port!).pair('123456', 'PDV 2');
      await store.write(printShareSecretKey, key.secret);
      PrintShareSettings(host: '127.0.0.1', port: server.port!, keyId: key.id, server: 'BALCAO').write(database);
      await introduction.tick();
      expect(sent, hasLength(3));

      // Suri Impressão antigo (sem identidade) ou caixa sem servidor: nada a mandar.
      host.identity = null;
      now = now.add(const Duration(hours: 1));
      await introduction.tick();
      PrintShareSettings.clear(database);
      now = now.add(const Duration(hours: 1));
      await introduction.tick();
      expect(sent, hasLength(3));
    });

    test('servidor fora: comprovante vai para o PDF e o caixa recebe FA331', () async {
      final pdf = _Pdf();
      final printer = SharedReceiptPrinter(settings: PrintShareSettings.read(database)!, locator: locator, fallback: pdf);
      await server.stop();
      await expectLater(printer.print('V2', [const ReceiptLine('x')]), throwsA(isA<SharedPrintFallback>().having((e) => e.code, 'code', 'FA331')));
      expect(pdf.saved, ['V2']);
    });

    /// O computador trocou de endereço (mesma porta).
    Future<void> move(String to) async {
      final port = server.port!;
      await server.stop();
      server = PrintShareServer(host);
      await server.start(port: port, address: InternetAddress(to));
      hosts = ['127.0.0.4', to];
    }

    test('endereço mudou: acha o computador, guarda e imprime uma vez só; as impressoras ficam', () async {
      await move('127.0.0.2');
      final pdf = _Pdf();
      await SharedReceiptPrinter(settings: PrintShareSettings.read(database)!, locator: locator, fallback: pdf).print('V4', [const ReceiptLine('x')]);
      expect(host.jobs, hasLength(1));
      expect(pdf.saved, isEmpty);
      final settings = PrintShareSettings.read(database)!;
      expect((settings.host, settings.thermalId, settings.a4Id, settings.server), ('127.0.0.2', 't1', 'a1', 'BALCAO'));
      await locator.run((client) => client.printers());
      expect(searches, 1);
    });

    test('a conferência de tempos em tempos já deixa o endereço certo', () async {
      await locator.check();
      expect(searches, 0);
      await move('127.0.0.2');
      await locator.check();
      expect(PrintShareSettings.read(database)!.host, '127.0.0.2');
    });

    test('outro Suri Impressão ou quem não prova o pareamento não é aceito', () async {
      await move('127.0.0.2');
      final other = PrintShareServer(_Host());
      final port = server.port!;
      await other.start(port: port, address: InternetAddress('127.0.0.1'));
      final fake = await HttpServer.bind('127.0.0.5', port);
      fake.listen((request) async {
        request.response.write('{"proof":"qualquer","printers":[]}');
        await request.response.close();
      });
      hosts = ['127.0.0.1', '127.0.0.5'];
      await locator.check();
      expect(PrintShareSettings.read(database)!.host, '127.0.0.1');
      // Quem ocupou o endereço antigo não reconhece este PDV: a busca acha o verdadeiro.
      hosts = ['127.0.0.1', '127.0.0.5', '127.0.0.2'];
      now = now.add(const Duration(minutes: 6));
      await locator.check();
      expect(PrintShareSettings.read(database)!.host, '127.0.0.2');
      await other.stop();
      await fake.close(force: true);
    });

    test('computador desligado: uma busca só a cada cinco minutos; na tela, procura na hora', () async {
      await server.stop();
      final pdf = _Pdf();
      final printer = SharedReceiptPrinter(settings: PrintShareSettings.read(database)!, locator: locator, fallback: pdf);
      for (final code in ['V5', 'V6']) {
        await expectLater(printer.print(code, [const ReceiptLine('x')]), throwsA(isA<SharedPrintFallback>()));
      }
      expect(searches, 1);
      expect(pdf.saved, ['V5', 'V6']);
      await expectLater(locator.run((client) => client.printers(), force: true), throwsA(isA<PrintShareException>()));
      expect(searches, 2);
      now = now.add(const Duration(minutes: 6));
      await locator.check();
      expect(searches, 3);
    });

    test('a conexão caiu depois do envio: não procura nem manda de novo', () async {
      final port = server.port!;
      await server.stop();
      final dropper = await ServerSocket.bind('127.0.0.1', port);
      dropper.listen((socket) => socket.listen((_) => socket.destroy(), onError: (_) {}));
      final pdf = _Pdf();
      await expectLater(
        SharedReceiptPrinter(settings: PrintShareSettings.read(database)!, locator: locator, fallback: pdf).print('V7', [const ReceiptLine('x')]),
        throwsA(isA<SharedPrintFallback>()),
      );
      expect(searches, 0);
      expect(pdf.saved, ['V7']);
      await dropper.close();
    });

    test('despareado durante a busca: não volta', () async {
      await move('127.0.0.2');
      final late = PrintShareLocator(database: database, secrets: store, search: (_, _) async {
        PrintShareSettings.clear(database);
        return '127.0.0.2';
      });
      await expectLater(late.run((client) => client.printers()), throwsA(isA<PrintShareException>()));
      expect(PrintShareSettings.read(database), isNull);
    });

    test('PDV removido no servidor: PDF e FA336', () async {
      host.keys.clear();
      final pdf = _Pdf();
      final printer = SharedReceiptPrinter(settings: PrintShareSettings.read(database)!, locator: locator, fallback: pdf);
      await expectLater(printer.print('V3', [const ReceiptLine('x')]), throwsA(isA<SharedPrintFallback>().having((e) => e.code, 'code', 'FA336')));
      expect(pdf.saved, ['V3']);
    });

    test('DANFE: na A4 do servidor com cópia guardada; servidor fora, na impressora daqui', () async {
      final calls = <String>[];
      final local = WindowsDanfePrinter(folder, shell: (verb, path) {
        calls.add(verb);
        return true;
      });
      final danfe = RoutedDanfePrinter(database: database, locator: locator, local: local);
      final pdf = Uint8List.fromList('%PDF-1.4'.codeUnits);
      final remote = await danfe.print('CHAVE1', pdf);
      expect(remote.result, DanfeResult.printed);
      expect(remote.file.existsSync(), isTrue);
      expect(host.jobs.single, ('a1', JobType.pdf, pdf.length));
      expect(calls, isEmpty);

      await server.stop();
      final here = await danfe.print('CHAVE2', pdf);
      expect(here.result, DanfeResult.printedHere);
      expect(calls, ['print']);

      PrintShareSettings.clear(database);
      expect((await danfe.print('CHAVE3', pdf)).result, DanfeResult.printed);
      expect(calls, ['print', 'print']);
    });
  });

  group('janela do servidor', () {
    late _Store store;
    late LocalDatabase database;
    late List<String> calls;
    var found = <FoundPrintServer>[];

    setUp(() {
      found = [];
      store = _Store();
      database = LocalDatabase.inMemory();
      calls = [];
    });
    tearDown(() => database.close());

    Future<void> open(WidgetTester tester, void Function(bool) done) async {
      tester.view.physicalSize = const Size(1400, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => done(await showPrintShareSetup(
              context,
              database: database,
              secrets: store,
              terminalName: 'PDV 2',
              connect: (host, port, key) => _FakeClient(host, '654321', calls),
              find: () async => found,
              search: (_, _) async => null,
            )),
            child: const Text('abrir'),
          ),
        ),
      ));
      await tester.tap(find.text('abrir'));
      await tester.pumpAndSettle();
    }

    testWidgets('código errado avisa; o certo pareia, escolhe as impressoras e salva', (tester) async {
      bool? saved;
      await open(tester, (value) => saved = value);
      await tester.enterText(find.byKey(const Key('print-share-address')), '192.168.0.20');
      await tester.enterText(find.byKey(const Key('print-share-code')), '111111');
      await tester.tap(find.byKey(const Key('print-share-pair')));
      await tester.pumpAndSettle();
      expect(find.text('CÓDIGO DE PAREAMENTO ERRADO.'), findsOneWidget);
      expect(store.values, isEmpty);

      await tester.enterText(find.byKey(const Key('print-share-code')), '654321');
      await tester.tap(find.byKey(const Key('print-share-pair')));
      await tester.pumpAndSettle();
      expect(calls.last, 'pair 654321 PDV 2');
      expect(store.values[printShareSecretKey], 'segredo');
      await tester.tap(find.byKey(const Key('print-share-thermal-t1')));
      await tester.tap(find.byKey(const Key('print-share-a4-a1')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('print-share-save')));
      await tester.pumpAndSettle();
      expect(saved, isTrue);
      final settings = PrintShareSettings.read(database)!;
      expect((settings.host, settings.port, settings.keyId, settings.server), ('192.168.0.20', printSharePort, 'k1', 'BALCAO'));
      expect((settings.thermalId, settings.thermalName, settings.a4Id), ('t1', 'Térmica do balcão', 'a1'));
      // O segredo nunca vai para o banco local.
      expect(database.setting(printShareSetting), isNot(contains('segredo')));
    });

    testWidgets('um computador na rede: já vem escolhido e só falta o código', (tester) async {
      found = const [FoundPrintServer(host: '192.168.0.31', port: printSharePort, name: 'BALCAO')];
      await open(tester, (_) {});
      expect(find.byKey(const Key('print-share-address')), findsNothing);
      await tester.enterText(find.byKey(const Key('print-share-code')), '654321');
      await tester.tap(find.byKey(const Key('print-share-pair')));
      await tester.pumpAndSettle();
      expect(PrintShareSettings.read(database)!.host, '192.168.0.31');
    });

    testWidgets('dois computadores: precisa escolher; dá para digitar o endereço', (tester) async {
      found = const [
        FoundPrintServer(host: '192.168.0.31', port: printSharePort, name: 'BALCAO'),
        FoundPrintServer(host: '192.168.0.32', port: printSharePort, name: 'ESCRITORIO'),
      ];
      await open(tester, (_) {});
      await tester.enterText(find.byKey(const Key('print-share-code')), '654321');
      FilledButton pair() => tester.widget<FilledButton>(find.byKey(const Key('print-share-pair')));
      expect(pair().onPressed, isNull);
      await tester.tap(find.byKey(const Key('print-share-manual')));
      await tester.pump();
      expect(find.byKey(const Key('print-share-address')), findsOneWidget);
      await tester.tap(find.byKey(const Key('print-share-server-192.168.0.32')));
      await tester.pump();
      expect(pair().onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('print-share-pair')));
      await tester.pumpAndSettle();
      expect(PrintShareSettings.read(database)!.host, '192.168.0.32');
    });

    testWidgets('desparear apaga o segredo e o servidor', (tester) async {
      await store.write(printShareSecretKey, 'segredo');
      const PrintShareSettings(host: '192.168.0.20', port: printSharePort, keyId: 'k1', server: 'BALCAO', thermalId: 't1').write(database);
      bool? saved;
      await open(tester, (value) => saved = value);
      expect(find.byKey(const Key('print-share-thermal-t1')), findsOneWidget);
      await tester.tap(find.byKey(const Key('print-share-unpair')));
      await tester.pumpAndSettle();
      expect(saved, isTrue);
      expect(store.values, isEmpty);
      expect(PrintShareSettings.read(database), isNull);
    });
  });
}
