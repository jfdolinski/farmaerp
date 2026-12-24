import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:print_server/central_signal.dart';
import 'package:print_server/share_state.dart';
import 'package:print_share/print_share.dart';

import 'print_server_test.dart' show FakeSystem;

/// O flutter_test troca a rede por uma falsa; a central aqui é um servidor na própria máquina.
class _RealNetwork extends HttpOverrides {}

void main() {
  late Directory folder;
  late ShareState state;
  late HttpServer central;
  final received = <(String?, Map<String, dynamic>)>[];
  var status = 200;

  ShareState open() => ShareState(system: FakeSystem(), file: File('${folder.path}/config.json'), name: 'BALCAO', version: '0.1.4');

  setUp(() async {
    HttpOverrides.global = _RealNetwork();
    received.clear();
    status = 200;
    folder = await Directory.systemTemp.createTemp('suri-sinal-');
    state = open();
    await state.load();
    central = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    central.listen((request) async {
      final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      received.add((request.headers.value('authorization'), body));
      request.response.statusCode = status;
      await request.response.close();
    });
  });
  tearDown(() async {
    await central.close(force: true);
    HttpOverrides.global = null;
    await folder.delete(recursive: true);
  });

  CentralSignal signal({bool allowHttp = true}) =>
      CentralSignal(apiUrl: 'http://127.0.0.1:${central.port}/', state: state, allowHttp: allowHttp);

  test('só manda depois que um caixa apresenta; a chave vai só para a central, e o caixa recebe o resumo', () async {
    final sender = signal();
    await sender.tick();
    expect(received, isEmpty);
    final identity = (await state.introduce())!;
    expect(identity.id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    final digest = await Sha256().hash(utf8.encode(state.centralToken));
    expect(identity.tokenHash, base64UrlEncode(digest.bytes).replaceAll('=', ''));
    expect(identity.tokenHash, hasLength(43));
    await state.updatePrinter(state.entries.first, shared: true, label: 'Térmica do balcão');
    await sender.tick();
    expect(received.single.$1, 'Bearer ${state.centralToken}');
    expect(received.single.$2, {'appVersion': '0.1.4', 'printers': ['Térmica do balcão']});
  });

  test('a identidade fica guardada, com a chave protegida; em endereço aberto nada sai', () async {
    final identity = (await state.introduce())!;
    expect(await state.file.readAsString(), isNot(contains(state.centralToken)));
    final again = open();
    await again.load();
    expect(again.introduced, isTrue);
    expect((await again.introduce())!, identity);
    await signal(allowHttp: false).tick();
    expect(received, isEmpty);
  });

  test('a central não conhece: espera dez minutos, ou o caixa apresentar de novo; fora do ar, tenta no próximo', () async {
    await state.introduce();
    final sender = signal();
    status = 401;
    await sender.tick();
    for (var i = 0; i < 10; i++) {
      await sender.tick();
    }
    expect(received, hasLength(1));
    await sender.tick();
    expect(received, hasLength(2));
    await state.introduce();
    status = 500;
    await sender.tick();
    await sender.tick();
    expect(received, hasLength(4));
  });

  test('pela rede: só o caixa pareado recebe a identidade', () async {
    final server = PrintShareServer(state);
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(server.stop);
    final client = PrintShareClient(host: '127.0.0.1', port: server.port!, key: PrintKey(id: 'x', secret: randomToken(32)));
    await expectLater(client.identity(), throwsA(isA<PrintShareException>()));
    expect(state.introduced, isFalse);
    await client.pair(state.pairingCode, 'PDV 2');
    final identity = (await client.identity())!;
    expect((identity.name, identity.version), ('BALCAO', '0.1.4'));
    expect(state.introduced, isTrue);
  });
}
