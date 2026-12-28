import 'dart:io';
import 'dart:typed_data';

import 'package:print_share/print_share.dart';
import 'package:test/test.dart';

class FakeHost implements PrintShareHost {
  @override
  String name = 'CAIXA-01';
  @override
  String version = '0.1.0';
  @override
  String pairingCode = '123456';
  @override
  List<SharedPrinter> printers = const [
    SharedPrinter(id: 'termica', name: 'Bematech MP-4200', kind: PrinterKind.thermal),
    SharedPrinter(id: 'a4', name: 'HP LaserJet', kind: PrinterKind.a4),
  ];
  final keys = <String, String>{};
  final names = <String, String>{};
  final jobs = <(String, JobType, Uint8List, String)>[];
  PrintFailure? failure;

  @override
  String? secretOf(String keyId) => keys[keyId];

  @override
  Future<void> addKey(PrintKey key, String terminalName) async {
    keys[key.id] = key.secret;
    names[key.id] = terminalName;
  }

  QueueJob? queued;
  ({String id, String tokenHash})? identity;

  @override
  Future<({String id, String tokenHash})?> introduce() async => identity;

  @override
  Future<QueueJob?> print(SharedPrinter printer, JobType type, Uint8List data, String keyId) async {
    if (failure != null) throw failure!;
    jobs.add((printer.id, type, data, keyId));
    return queued;
  }
}

class FakeJob implements QueueJob {
  QueueReading reading = const QueueReading(QueueState.waiting);
  bool cancelable = true;
  int canceled = 0;
  int reads = 0;

  /// Leituras (a partir da 1ª) que ficam sem resposta.
  Set<int> unknownReads = {};

  @override
  Future<QueueReading> read() async {
    reads += 1;
    return unknownReads.contains(reads) ? const QueueReading(QueueState.unknown) : reading;
  }

  @override
  Future<bool> cancel() async {
    canceled += 1;
    return cancelable;
  }
}

void main() {
  group('fila do Windows', () {
    test('situações do trabalho e da impressora', () {
      expect(windowsReading(job: null), const QueueReading(QueueState.left));
      expect(windowsReading(job: 0x80), const QueueReading(QueueState.left));
      expect(windowsReading(job: 0x1000 | 0x2000), const QueueReading(QueueState.left));
      expect(windowsReading(job: 0x4), const QueueReading(QueueState.removed));
      expect(windowsReading(job: 0x10), const QueueReading(QueueState.waiting));
      expect(windowsReading(job: 0x40 | 0x2), const QueueReading(QueueState.waiting, QueueReason.paper));
      expect(windowsReading(job: 0, printer: 0x10), const QueueReading(QueueState.waiting, QueueReason.paper));
      expect(windowsReading(job: 0, printer: 0x400000), const QueueReading(QueueState.waiting, QueueReason.door));
      expect(windowsReading(job: 0, attributes: 0x400), const QueueReading(QueueState.waiting, QueueReason.offline));
      expect(windowsReading(job: 0, printer: 0x1), const QueueReading(QueueState.waiting, QueueReason.paused));
      expect(windowsReading(job: 0x2), const QueueReading(QueueState.waiting, QueueReason.attention));
    });

    Future<(FakeJob, List<(QueueOutcome, QueueReason?)>, QueueWatch)> watch(QueueReading first) async {
      final job = FakeJob()..reading = first;
      final seen = <(QueueOutcome, QueueReason?)>[];
      final watch = QueueWatch(
        job,
        onChange: (outcome, reason) => seen.add((outcome, reason)),
        step: const Duration(milliseconds: 10),
        limit: const Duration(milliseconds: 50),
        slowStep: const Duration(milliseconds: 10),
      );
      addTearDown(watch.close);
      return (job, seen, watch);
    }

    Future<void> pause() => Future<void>.delayed(const Duration(milliseconds: 300));

    test('saiu da fila: avisa uma vez', () async {
      final (_, seen, _) = await watch(const QueueReading(QueueState.left));
      await pause();
      expect(seen, [(QueueOutcome.left, null)]);
    });

    test('parado: avisa com o motivo, muda o motivo e some quando a impressora volta', () async {
      final (job, seen, _) = await watch(const QueueReading(QueueState.waiting, QueueReason.paper));
      await pause();
      job.reading = const QueueReading(QueueState.waiting, QueueReason.door);
      await pause();
      job.reading = const QueueReading(QueueState.left);
      await pause();
      expect(seen, [(QueueOutcome.stuck, QueueReason.paper), (QueueOutcome.stuck, QueueReason.door), (QueueOutcome.left, null)]);
    });

    test('uma consulta sem resposta no limite não esconde o trabalho parado', () async {
      final (job, seen, _) = await watch(const QueueReading(QueueState.waiting));
      job.unknownReads = {4, 5, 6};
      await pause();
      expect(seen, [(QueueOutcome.stuck, null)]);
    });

    test('sem resposta: termina sem confirmação; fechado não avisa mais', () async {
      final (_, seen, _) = await watch(const QueueReading(QueueState.unknown));
      final (_, closed, second) = await watch(const QueueReading(QueueState.waiting));
      second.close();
      await pause();
      expect(seen, [(QueueOutcome.unconfirmed, null)]);
      expect(closed, isEmpty);
    });
  });

  late FakeHost host;
  late PrintShareServer server;
  var now = DateTime.utc(2026, 12, 16, 10);

  setUp(() async {
    now = DateTime.utc(2026, 12, 16, 10);
    host = FakeHost();
    server = PrintShareServer(host, clock: () => now, maxWrongCodes: 3);
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
  });
  tearDown(() => server.stop());

  PrintShareClient client({PrintKey? key}) => PrintShareClient(host: '127.0.0.1', port: server.port!, key: key, clock: () => now);

  Future<PrintShareError?> failure(Future<Object?> Function() action) async {
    try {
      await action();
      return null;
    } on PrintShareException catch (error) {
      return error.error;
    }
  }

  test('informações sem pareamento; listar e imprimir só pareado', () async {
    expect(await client().info(), (name: 'CAIXA-01', version: '0.1.0'));
    expect(await failure(() => client().printers()), PrintShareError.unauthorized);
    expect(await failure(() => client(key: const PrintKey(id: 'x', secret: 'AAAA')).printers()), PrintShareError.unauthorized);
  });

  test('pareia com o código: o segredo é o mesmo dos dois lados e não passa aberto', () async {
    final pdv = client();
    final key = await pdv.pair('123456', 'Caixa 2');
    expect(host.keys[key.id], key.secret);
    expect(host.names[key.id], 'Caixa 2');
    expect(decodeToken(key.secret), hasLength(32));
    final printers = await pdv.printers();
    expect(printers.map((p) => (p.id, p.kind)), [('termica', PrinterKind.thermal), ('a4', PrinterKind.a4)]);
  });

  test('código errado recusa; depois de 3 seguidos trava até o tempo passar ou vir código novo', () async {
    expect(await failure(() => client().pair('000000', 'Caixa 2')), PrintShareError.wrongCode);
    expect(await failure(() => client().pair('000001', 'Caixa 2')), PrintShareError.wrongCode);
    expect(await failure(() => client().pair('000002', 'Caixa 2')), PrintShareError.wrongCode);
    expect(await failure(() => client().pair('123456', 'Caixa 2')), PrintShareError.locked);
    now = now.add(const Duration(minutes: 6));
    expect((await client().pair('123456', 'Caixa 2')).id, isNotEmpty);
    expect(host.keys, hasLength(1));
  });

  test('imprime bobina na térmica e PDF na A4; tipo trocado ou impressora que saiu é recusado', () async {
    final pdv = client();
    final key = await pdv.pair('123456', 'Caixa 2');
    await pdv.printEscPos('termica', Uint8List.fromList([0x1B, 0x40, 0x41]));
    await pdv.printPdf('a4', Uint8List.fromList('%PDF-1.4'.codeUnits));
    expect(host.jobs.map((job) => (job.$1, job.$2, job.$3.length, job.$4)), [
      ('termica', JobType.escpos, 3, key.id),
      ('a4', JobType.pdf, 8, key.id),
    ]);
    expect(await failure(() => pdv.printPdf('termica', Uint8List.fromList([1]))), PrintShareError.printerMissing);
    expect(await failure(() => pdv.printEscPos('outra', Uint8List.fromList([1]))), PrintShareError.printerMissing);
    host.failure = const PrintFailure('Sem papel');
    Object? error;
    try {
      await pdv.printEscPos('termica', Uint8List.fromList([1]));
    } catch (e) {
      error = e;
    }
    expect(error, isA<PrintShareException>().having((e) => e.error, 'error', PrintShareError.printFailed).having((e) => e.detail, 'detail', 'Sem papel'));
  });

  test('acompanha e tira da fila só o trabalho do próprio PDV; servidor fora não vira falha', () async {
    final pdv = client();
    await pdv.pair('123456', 'Caixa 2');
    expect(await pdv.printEscPos('termica', Uint8List.fromList([1])), isNull);
    final queued = FakeJob()..reading = const QueueReading(QueueState.waiting, QueueReason.paper);
    host.queued = queued;
    final job = (await pdv.printEscPos('termica', Uint8List.fromList([1, 2])))!;
    expect(await job.read(), const QueueReading(QueueState.waiting, QueueReason.paper));
    expect(await job.cancel(), isTrue);
    expect(queued.canceled, 1);
    queued.cancelable = false;
    now = now.add(const Duration(seconds: 1));
    expect(await job.cancel(), isFalse);

    // Outro PDV pareado, com o endereço do trabalho do primeiro: não acha.
    final other = client();
    await other.pair('123456', 'Caixa 3');
    pdv.key = other.key;
    expect((await job.read()).state, QueueState.unknown);
    expect(await job.cancel(), isFalse);
    expect(queued.canceled, 2);

    await server.stop();
    expect((await job.read()).state, QueueState.unknown);
  });

  test('PDV removido no Suri Impressão deixa de imprimir; relógio muito diferente também', () async {
    final pdv = client();
    final key = await pdv.pair('123456', 'Caixa 2');
    final skewed = PrintShareClient(host: '127.0.0.1', port: server.port!, key: key, clock: () => now.add(const Duration(minutes: 10)));
    expect(await failure(() => skewed.printers()), PrintShareError.unauthorized);
    host.keys.remove(key.id);
    expect(await failure(() => pdv.printers()), PrintShareError.unauthorized);
  });

  test('servidor desligado: offline', () async {
    final port = server.port!;
    await server.stop();
    final pdv = PrintShareClient(host: '127.0.0.1', port: port, key: const PrintKey(id: 'x', secret: 'AAAA'));
    expect(await failure(() => pdv.printers()), PrintShareError.offline);
  });

  group('radar', () {
    test('acha quem atende na porta e mostra o nome; endereço vazio ou de outro programa não entra', () async {
      final other = await ServerSocket.bind('127.0.0.3', server.port!);
      other.listen((socket) => socket.destroy());
      final found = await findPrintServers(port: server.port!, hosts: ['127.0.0.2', '127.0.0.3', '127.0.0.1']);
      expect(found.map((item) => (item.host, item.name)), [('127.0.0.1', 'CAIXA-01')]);
      await other.close();
    });

    test('a busca termina no limite mesmo com alguém que não responde', () async {
      final mute = await ServerSocket.bind('127.0.0.3', 0);
      mute.listen((_) {});
      final watch = Stopwatch()..start();
      final found = await sweepPrintServers(['127.0.0.3'], mute.port, (host) => PrintShareClient(host: host, port: mute.port).info(),
          limit: const Duration(milliseconds: 500));
      expect(found, isEmpty);
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      await mute.close();
    });

    test('só o computador pareado prova; repassada de outro endereço, não vale', () async {
      final pdv = client();
      final key = await pdv.pair('123456', 'Caixa 2');
      expect(await pdv.proves(), isTrue);
      expect(await client(key: PrintKey(id: key.id, secret: randomToken(32))).proves(), isFalse);
      expect(await client(key: const PrintKey(id: 'x', secret: 'AAAA')).proves(), isFalse);

      // Quem finge ser o servidor em outro endereço e repassa a pergunta ao verdadeiro.
      final target = '/v1/prove?nonce=abcdefghijklmnopqrst&host=192.0.2.9';
      final time = now.millisecondsSinceEpoch;
      final http = HttpClient();
      final request = await http.getUrl(Uri.parse('http://127.0.0.1:${server.port}$target'));
      request.headers
        ..set('x-suri-key', key.id)
        ..set('x-suri-time', '$time')
        ..set('x-suri-sign', await signRequest(key.secret, 'GET', target, time, await sha256Hex(const [])));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 404);
      http.close(force: true);
    });

    test('sem conectar, nada foi mandado; caiu depois, pode ter chegado', () async {
      Future<bool?> sentTo(int port) async {
        try {
          await PrintShareClient(host: '127.0.0.1', port: port, key: const PrintKey(id: 'x', secret: 'AAAA')).printers();
          return null;
        } on PrintShareException catch (error) {
          expect(error.error, PrintShareError.offline);
          return error.sent;
        }
      }

      final dropper = await ServerSocket.bind('127.0.0.1', 0);
      dropper.listen((socket) => socket.listen((_) => socket.destroy(), onError: (_) {}));
      expect(await sentTo(dropper.port), isTrue);
      final port = dropper.port;
      await dropper.close();
      expect(await sentTo(port), isFalse);
    });

    test('candidatos: endereços sem repetir, dentro da rede privada', () async {
      final hosts = await printServerCandidates();
      expect(hosts.toSet(), hasLength(hosts.length));
      expect(hosts.where((host) => host.startsWith('127.') || host.startsWith('169.254.')), isEmpty);
    });
  });

  test('assinatura não vale para outro pedido nem pode ser repetida', () async {
    final key = await client().pair('123456', 'Caixa 2');
    final time = now.millisecondsSinceEpoch;
    final body = Uint8List.fromList([1, 2, 3]);
    final sign = await signRequest(key.secret, 'POST', '/v1/print?printer=termica&type=escpos', time, await sha256Hex(body));
    Future<int> send(String target, List<int> payload) async {
      final http = HttpClient();
      try {
        final request = await http.openUrl('POST', Uri.parse('http://127.0.0.1:${server.port}$target'));
        request.headers
          ..set('x-suri-key', key.id)
          ..set('x-suri-time', '$time')
          ..set('x-suri-sign', sign);
        request.add(payload);
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      } finally {
        http.close(force: true);
      }
    }

    expect(await send('/v1/print?printer=termica&type=escpos', [9, 9, 9]), 401);
    expect(await send('/v1/print?printer=a4&type=pdf', body), 401);
    expect(await send('/v1/print?printer=termica&type=escpos', body), 200);
    expect(await send('/v1/print?printer=termica&type=escpos', body), 401);
    expect(host.jobs, hasLength(1));
  });
}
