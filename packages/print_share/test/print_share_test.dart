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

  @override
  Future<void> print(SharedPrinter printer, JobType type, Uint8List data, String keyId) async {
    if (failure != null) throw failure!;
    jobs.add((printer.id, type, data, keyId));
  }
}

void main() {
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
