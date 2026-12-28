import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:print_server/updater.dart';

/// O flutter_test troca a rede por uma falsa; o servidor aqui é de verdade, na própria máquina.
class _RealNetwork extends HttpOverrides {}

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  test('as chaves são as de scripts/release/update-keys.json', () {
    final file = jsonDecode(File('../../scripts/release/update-keys.json').readAsStringSync()) as Map<String, dynamic>;
    expect(updatePublicKeys, (file['keys'] as List).cast<String>());
  });

  test('compara versões', () {
    expect(isNewer('0.1.10', '0.1.9'), isTrue);
    expect(isNewer('0.1.9', '0.1.9'), isFalse);
    expect(isNewer('x', '0.1.0'), isFalse);
  });

  group('baixa, confere e instala', () {
    late HttpServer server;
    late Directory folder;
    late SimpleKeyPair keyPair;
    late String publicKey;
    late List<int> content;
    late Map<String, Object?> release;
    var downloads = 0;

    Future<String> sign(String version, String sha256, int size) async {
      final message = utf8.encode('farmaerp-release-v1\nprint_server\nwindows\n$version\n$sha256\n$size');
      return base64.encode((await Ed25519().sign(message, keyPair: keyPair)).bytes);
    }

    setUp(() async {
      HttpOverrides.global = _RealNetwork();
      folder = await Directory.systemTemp.createTemp('suri-update-');
      keyPair = await Ed25519().newKeyPair();
      publicKey = base64.encode((await keyPair.extractPublicKey()).bytes);
      content = List.generate(5000, (i) => i % 251);
      final sha256 = _hex((await Sha256().hash(content)).bytes);
      release = {'version': '0.2.0', 'size': content.length, 'sha256': sha256, 'signature': await sign('0.2.0', sha256, content.length)};
      downloads = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.uri.path == '/suri-impressao/versao') {
          request.response.write(jsonEncode(release));
        } else if (request.uri.path == '/suri-impressao') {
          downloads += 1;
          request.response.add(content);
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
    });
    tearDown(() async {
      await server.close(force: true);
      HttpOverrides.global = null;
      await folder.delete(recursive: true);
    });

    AppUpdater updater({String current = '0.1.0', DateTime? now, DateTime? lastJob, List<String>? ran, bool window = false}) => AppUpdater(
      apiUrl: 'http://127.0.0.1:${server.port}/',
      currentVersion: current,
      directory: folder,
      lastJobAt: () => lastJob,
      keys: [publicKey],
      allowHttp: true,
      clock: () => now ?? DateTime(2026, 12, 16, 3),
      windowVisible: () async => window,
      run: (path) async => ran?.add(path),
    );

    test('versão nova assinada: baixa, confere e instala de madrugada sem impressão recente', () async {
      final ran = <String>[];
      final quiet = updater(ran: ran, lastJob: DateTime(2026, 12, 16, 2, 30));
      await quiet.check();
      expect(quiet.ready, '0.2.0');
      expect(File(ran.isEmpty ? '${folder.path}/Suri-Impressao-Setup-0.2.0.exe' : ran.single).readAsBytesSync(), content);
      await quiet.applyIfQuiet();
      expect(ran.single, endsWith('Suri-Impressao-Setup-0.2.0.exe'));
    });

    test('de dia ou com impressão há pouco, espera; o botão instala na hora', () async {
      final ran = <String>[];
      final day = updater(ran: ran, now: DateTime(2026, 12, 16, 14));
      await day.check();
      await day.applyIfQuiet();
      expect(ran, isEmpty);
      final busy = updater(ran: ran, now: DateTime(2026, 12, 16, 3), lastJob: DateTime(2026, 12, 16, 2, 55));
      await busy.check();
      await busy.applyIfQuiet();
      expect(ran, isEmpty);
      await busy.apply();
      expect(ran, hasLength(1));
      expect(busy.installing, isTrue);
    });

    test('ao abrir, instala sozinha a qualquer hora; imprimindo agora, espera', () async {
      final ran = <String>[];
      final busy = updater(ran: ran, now: DateTime(2026, 12, 16, 14), lastJob: DateTime(2026, 12, 16, 13, 59, 30));
      await busy.opened();
      expect(busy.ready, '0.2.0');
      expect(ran, isEmpty);
      final idle = updater(ran: ran, now: DateTime(2026, 12, 16, 14), lastJob: DateTime(2026, 12, 16, 13, 50));
      await idle.opened();
      expect(ran, hasLength(1));
      await idle.applyIfOpened();
      expect(ran, hasLength(1), reason: 'já está instalando');
    });

    test('depois de atualizar, a janela volta como estava', () async {
      for (final open in [true, false]) {
        await updater(ran: [], window: open).opened();
        final next = updater(current: '0.2.0');
        expect(await next.resume(), open);
        expect(await next.resume(), isFalse, reason: 'vale uma vez só');
      }
    });

    test('instalação que não deu certo não se repete a cada abertura; o botão ainda instala', () async {
      final ran = <String>[];
      await updater(ran: ran).opened();
      final again = updater(ran: ran);
      expect(await again.resume(), isFalse);
      await again.opened();
      expect(ran, hasLength(1));
      await again.apply();
      expect(ran, hasLength(2));
    });

    test('instalador que não abre: volta ao normal, sem travar em Atualizando', () async {
      final broken = AppUpdater(
        apiUrl: 'http://127.0.0.1:${server.port}/', currentVersion: '0.1.0', directory: folder, lastJobAt: () => null, keys: [publicKey],
        allowHttp: true, run: (_) async => throw const FileSystemException('bloqueado'),
      );
      await broken.opened();
      expect(broken.installing, isFalse);
      expect(broken.ready, '0.2.0');
    });

    test('assinatura de outra chave, arquivo trocado ou versão igual: não fica pronta', () async {
      final same = updater(current: '0.2.0');
      await same.check();
      expect(same.ready, isNull);
      expect(downloads, 0);

      release['signature'] = base64.encode(List.filled(64, 7));
      final forged = updater();
      await forged.check();
      expect(forged.ready, isNull);
      expect(downloads, 0, reason: 'sem assinatura válida nem baixa');

      release['signature'] = await sign('0.2.0', '0' * 64, content.length);
      release['sha256'] = '0' * 64;
      final swapped = updater();
      await swapped.check();
      expect(swapped.ready, isNull);
      expect(downloads, 1);
      expect(folder.listSync(), isEmpty, reason: 'o arquivo que não confere é apagado');
    });
  });
}
