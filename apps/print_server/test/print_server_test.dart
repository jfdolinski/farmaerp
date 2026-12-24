import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:print_server/home_screen.dart';
import 'package:print_server/main.dart';
import 'package:print_server/share_state.dart';
import 'package:print_server/windows_system.dart';
import 'package:print_share/print_share.dart';

class FakeSystem implements SystemBridge {
  List<String> installed = ['Bematech MP-4200 TH', 'HP LaserJet Pro'];
  final raw = <(String, int)>[];
  final pdfs = <(String, int)>[];
  PrintFailure? failure;
  @override
  bool startsWithWindows = false;

  @override
  List<String> installedPrinters() => installed;

  @override
  Future<QueueJob?> printRaw(String printer, Uint8List data, String documentName) async {
    if (failure != null) throw failure!;
    raw.add((printer, data.length));
    return queued;
  }

  QueueJob? queued;

  @override
  Future<void> printPdf(String printer, Uint8List pdf, String documentName) async {
    if (failure != null) throw failure!;
    pdfs.add((printer, pdf.length));
  }

  // Proteção falsa, mas que não deixa o segredo aberto no arquivo.
  @override
  String protect(String text) => 'protegido:${text.split('').reversed.join()}';

  @override
  String unprotect(String text) {
    if (!text.startsWith('protegido:')) throw StateError('DPAPI');
    return text.substring(10).split('').reversed.join();
  }
}

class _Stuck implements QueueJob {
  @override
  Future<QueueReading> read() async => const QueueReading(QueueState.waiting, QueueReason.paper);
  @override
  Future<bool> cancel() async => true;
}

/// O flutter_test troca a rede por uma falsa; o servidor aqui é de verdade, na própria máquina.
class _RealNetwork extends HttpOverrides {}

void main() {
  late Directory folder;
  late FakeSystem system;
  late ShareState state;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('suri-impressao-');
    system = FakeSystem();
    state = ShareState(system: system, file: File('${folder.path}/config.json'), name: 'CAIXA-01', version: '0.1.0');
    await state.load();
  });
  tearDown(() => folder.delete(recursive: true));

  PrinterEntry entry(String name) => state.entries.firstWhere((item) => item.windowsName == name);

  group('impressoras e arquivo', () {
    test('as instaladas entram sem compartilhar; o tipo é adivinhado pelo nome', () {
      expect(state.entries.map((e) => (e.windowsName, e.kind, e.shared)), [
        ('Bematech MP-4200 TH', PrinterKind.thermal, false),
        ('HP LaserJet Pro', PrinterKind.a4, false),
      ]);
      expect(state.printers, isEmpty);
      expect(state.pairingCode, matches(RegExp(r'^\d{6}$')));
    });

    test('compartilhar, tipo e nome ficam no arquivo; segredo do PDV vai protegido', () async {
      await state.updatePrinter(entry('Bematech MP-4200 TH'), shared: true, label: 'Térmica do balcão');
      await state.updatePrinter(entry('HP LaserJet Pro'), shared: true, kind: PrinterKind.a4);
      await state.addKey(const PrintKey(id: 'k1', secret: 'segredo-do-pdv'), 'Caixa 2');
      final text = await File('${folder.path}/config.json').readAsString();
      expect(text, isNot(contains('segredo-do-pdv')));

      final again = ShareState(system: system, file: File('${folder.path}/config.json'), name: 'CAIXA-01', version: '0.1.0');
      await again.load();
      expect(again.printers.map((p) => (p.name, p.kind)), [('Térmica do balcão', PrinterKind.thermal), ('HP LaserJet Pro', PrinterKind.a4)]);
      expect(again.secretOf('k1'), 'segredo-do-pdv');
      expect(again.terminals.single.name, 'Caixa 2');
      expect(again.pairingCode, state.pairingCode);
    });

    test('impressora que saiu do Windows some do PDV, mas fica guardada', () async {
      await state.updatePrinter(entry('HP LaserJet Pro'), shared: true);
      system.installed = ['Bematech MP-4200 TH'];
      state.refreshPrinters();
      expect(state.printers, isEmpty);
      expect(entry('HP LaserJet Pro').installed, isFalse);
    });

    test('parear troca o código; código novo libera o travado', () async {
      final before = state.pairingCode;
      var released = 0;
      state.onNewCode = () => released += 1;
      await state.addKey(const PrintKey(id: 'k1', secret: 's'), 'Caixa 2');
      expect(state.pairingCode, isNot(before));
      await state.newCode();
      expect(released, 1);
    });
  });

  group('pela rede, de ponta a ponta', () {
    late PrintShareServer server;

    setUp(() async {
      HttpOverrides.global = _RealNetwork();
      await state.updatePrinter(entry('Bematech MP-4200 TH'), shared: true);
      await state.updatePrinter(entry('HP LaserJet Pro'), shared: true);
      server = PrintShareServer(state);
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    });
    tearDown(() async {
      await server.stop();
      HttpOverrides.global = null;
    });

    test('PDV pareia, lista e imprime; o app registra cada trabalho e a falha', () async {
      final pdv = PrintShareClient(host: '127.0.0.1', port: server.port!);
      await pdv.pair(state.pairingCode, 'Caixa 2');
      final printers = await pdv.printers();
      final thermal = printers.firstWhere((p) => p.kind == PrinterKind.thermal);
      final a4 = printers.firstWhere((p) => p.kind == PrinterKind.a4);
      await pdv.printEscPos(thermal.id, Uint8List.fromList([0x1B, 0x40]));
      await pdv.printPdf(a4.id, Uint8List.fromList('%PDF'.codeUnits));
      expect(system.raw, [('Bematech MP-4200 TH', 2)]);
      expect(system.pdfs, [('HP LaserJet Pro', 4)]);
      system.failure = const PrintFailure('Impressora sem papel.');
      await expectLater(
        pdv.printEscPos(thermal.id, Uint8List.fromList([1])),
        throwsA(isA<PrintShareException>().having((e) => e.detail, 'detail', 'Impressora sem papel.')),
      );
      expect(state.jobs.map((job) => (job.terminal, job.type, job.failure)), [
        ('Caixa 2', JobType.escpos, 'Impressora sem papel.'),
        ('Caixa 2', JobType.pdf, null),
        ('Caixa 2', JobType.escpos, null),
      ]);
      expect(state.terminals.single.lastUsedAt, isNotNull);
    });

    test('PDV removido não imprime mais', () async {
      final pdv = PrintShareClient(host: '127.0.0.1', port: server.port!);
      await pdv.pair(state.pairingCode, 'Caixa 2');
      await state.removeTerminal(state.terminals.single);
      await expectLater(pdv.printers(), throwsA(isA<PrintShareException>().having((e) => e.error, 'error', PrintShareError.unauthorized)));
    });
  });

  group('tela', () {
    Future<void> open(WidgetTester tester, {String? startError}) async {
      tester.view.physicalSize = const Size(1400, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(PrintServerApp(
        home: HomeScreen(
          state: state,
          addresses: const ['192.168.0.20'],
          startError: startError,
          startsWithWindows: ValueNotifier(false),
        ),
      ));
    }

    testWidgets('mostra endereço e código; compartilha, troca o código e imprime o teste', (tester) async {
      await open(tester);
      expect(find.text('192.168.0.20'), findsOneWidget);
      expect(find.text(state.pairingCode), findsOneWidget);
      await tester.tap(find.byKey(const Key('share-Bematech MP-4200 TH')));
      await tester.pump();
      expect(state.printers.single.name, 'Bematech MP-4200 TH');

      final before = state.pairingCode;
      await tester.tap(find.byKey(const Key('new-code')));
      await tester.pump();
      expect(find.text(state.pairingCode), findsOneWidget);
      expect(state.pairingCode, isNot(before));

      await tester.tap(find.byKey(const Key('test-Bematech MP-4200 TH')));
      await tester.pump();
      expect(system.raw.single.$1, 'Bematech MP-4200 TH');
      expect(find.text('Teste enviado para Bematech MP-4200 TH.'), findsOneWidget);
    });

    testWidgets('cupom parado na fila aparece com o motivo', (tester) async {
      await open(tester);
      system.queued = _Stuck();
      await state.print(
        SharedPrinter(id: entry('Bematech MP-4200 TH').id, name: 'Térmica', kind: PrinterKind.thermal),
        JobType.escpos,
        Uint8List.fromList([1]),
        'k9',
      );
      await tester.pump();
      expect(find.text('Enviado à fila'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      for (var i = 0; i < 20; i += 1) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(find.text('Parado na fila: sem papel'), findsOneWidget);
      state.dispose();
    });

    testWidgets('remove o PDV pareado depois de confirmar', (tester) async {
      await tester.runAsync(() => state.addKey(const PrintKey(id: 'k1', secret: 's'), 'Caixa 2'));
      await open(tester);
      expect(find.text('Caixa 2'), findsOneWidget);
      await tester.tap(find.byKey(const Key('remove-k1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remover').last);
      await tester.pumpAndSettle();
      expect(state.terminals, isEmpty);
      expect(find.text('Caixa 2'), findsNothing);
    });

    testWidgets('porta ocupada: avisa no lugar do endereço', (tester) async {
      await open(tester, startError: 'A porta 47640 já está em uso.');
      expect(find.byKey(const Key('start-error')), findsOneWidget);
      expect(find.byKey(const Key('pairing-code')), findsNothing);
    });
  });
}
