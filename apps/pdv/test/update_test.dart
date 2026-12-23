import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:farmaerp_pdv/update/update_api.dart';
import 'package:farmaerp_pdv/update/update_service.dart';
import 'package:farmaerp_pdv/update/update_signature.dart';
import 'package:flutter_test/flutter_test.dart';

/// Central falsa: oferece uma versão, entrega o arquivo (em partes, se pedir) e guarda os relatos.
class FakeUpdateApi implements UpdateApi {
  AvailableRelease? offered;
  List<int> content = const [];
  int? cutAt;
  final reports = <Map<String, String?>>[];
  final ranges = <int>[];
  int checks = 0;

  @override
  Future<AvailableRelease?> check({required String accessToken, required String platform, required String current}) async {
    checks += 1;
    return offered;
  }

  @override
  Future<void> download({required String accessToken, required String releaseId, required File target}) async {
    final already = target.existsSync() ? target.lengthSync() : 0;
    ranges.add(already);
    final end = cutAt ?? content.length;
    cutAt = null;
    target.writeAsBytesSync(content.sublist(already, end), mode: FileMode.append);
  }

  @override
  Future<void> report({required String accessToken, required String releaseId, required String status, String? detail}) async {
    reports.add({'id': releaseId, 'status': status, 'detail': detail});
  }
}

void main() {
  late Directory root;
  late FakeUpdateApi api;
  late SimpleKeyPair keys;
  late String publicKey;
  late List<List<Object>> launched;

  Future<AvailableRelease> release(List<int> content, {String version = '1.1.0', String id = 'r-1', bool badSignature = false, String platform = 'windows'}) async {
    final sha = (await Sha256().hash(content)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final manifest = ReleaseManifest(app: 'pdv', platform: platform, version: version, sha256: sha, size: content.length);
    final signer = badSignature ? await Ed25519().newKeyPair() : keys;
    final signature = await Ed25519().sign(manifest.message(), keyPair: signer);
    return AvailableRelease(
      id: id, app: 'pdv', platform: platform, version: version,
      fileName: platform == 'android' ? 'suri-pdv-$version.apk' : 'Suri-PDV-Setup-$version.exe',
      size: content.length, sha256: sha, signature: base64.encode(signature.bytes),
    );
  }

  UpdateService service({String version = '1.0.0', String platform = 'windows'}) => UpdateService(
    api: api,
    accessToken: () async => 'token',
    directory: Directory('${root.path}/updates'),
    databaseFile: File('${root.path}/data/farmaerp.db'),
    currentVersion: version,
    platform: platform,
    publicKeys: [publicKey],
    installerCache: File('${root.path}/app/installer/Suri-PDV-Setup.exe'),
    launch: (installer, arguments) async => launched.add([installer, arguments]),
  );

  setUp(() async {
    root = Directory.systemTemp.createTempSync('farmaerp-update-');
    api = FakeUpdateApi();
    keys = await Ed25519().newKeyPair();
    publicKey = base64.encode((await keys.extractPublicKey()).bytes);
    launched = [];
    File('${root.path}/data/farmaerp.db')
      ..createSync(recursive: true)
      ..writeAsStringSync('banco da versão 1.0.0');
    File('${root.path}/app/installer/Suri-PDV-Setup.exe')
      ..createSync(recursive: true)
      ..writeAsStringSync('instalador 1.0.0');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('as chaves do PDV são as de scripts/release/update-keys.json', () {
    final file = jsonDecode(File('../../scripts/release/update-keys.json').readAsStringSync()) as Map<String, dynamic>;
    expect(builtInUpdatePublicKeys, (file['keys'] as List).cast<String>());
    // A produção tem outro par: nenhuma chave vale nos dois ambientes.
    expect((file['production'] as List).where((key) => builtInUpdatePublicKeys.contains(key)), isEmpty);
  });

  test('a assinatura feita pelo CI (Node) confere aqui, com o mesmo texto', () async {
    // Vetor gerado com scripts/release/release-format.mjs e uma chave só de teste.
    const manifest = ReleaseManifest(app: 'pdv', platform: 'windows', version: '1.2.3', sha256: 'abababababababababababababababababababababababababababababababab', size: 1234);
    const key = '4QEz75MjJd2nYEfitDNNoY+r+dsiHWAqVx04bVxNVQE=';
    const signature = '/vh8UA46rC/GI0QWkZOZYM9iYeqoZw1eR4anrh/sWlD8TEUHdrW+0Pv2xh9YYjXPaNBvjTae9Wch9ouKwpbKCw==';
    expect(await verifyReleaseSignature(manifest, signature, [key]), isTrue);
    expect(await verifyReleaseSignature(const ReleaseManifest(app: 'pdv', platform: 'windows', version: '1.2.4', sha256: 'abababababababababababababababababababababababababababababababab', size: 1234), signature, [key]), isFalse);
    expect(await verifyReleaseSignature(manifest, signature, []), isFalse);
    expect(await verifyReleaseSignature(manifest, 'não é base64', [key]), isFalse);
  });

  test('baixa em partes, confere e fica pronta; informa a central', () async {
    final content = List<int>.generate(5000, (i) => i % 251);
    api.offered = await release(content);
    api.content = content;
    api.cutAt = 1200;
    final updates = service();
    await updates.load();
    // Primeira tentativa cai no meio: a parte fica guardada e não vira "pronta".
    await updates.tick();
    expect(updates.hasReady, isFalse);
    await updates.tick();
    expect(api.ranges, [0, 1200]);
    expect(updates.hasReady, isTrue);
    expect(updates.readyVersion, '1.1.0');
    expect(api.reports, [{'id': 'r-1', 'status': 'downloaded', 'detail': null}]);
    // Com uma versão pronta, não pergunta de novo.
    final checks = api.checks;
    await updates.tick();
    expect(api.checks, checks);
  });

  test('busca na hora (Atualizar o PDV): pronta, já atualizado, falha de rede e download pela metade; aviso nas telas', () async {
    final content = List<int>.generate(4000, (i) => i % 13);
    final updates = service();
    await updates.load();
    expect(updates.ready.value, isNull);
    // Nada liberado para o terminal.
    expect(await updates.checkNow(), UpdateCheck.upToDate);
    // Download pela metade: falha, e a próxima busca continua de onde parou.
    api.offered = await release(content);
    api.content = content;
    api.cutAt = 1000;
    expect(await updates.checkNow(), UpdateCheck.failed);
    expect(updates.ready.value, isNull);
    expect(await updates.checkNow(), UpdateCheck.ready);
    expect(updates.ready.value, '1.1.0');
    // Já pronta: não pergunta de novo.
    final checks = api.checks;
    expect(await updates.checkNow(), UpdateCheck.ready);
    expect(api.checks, checks);
    // Instalando, o aviso some.
    await updates.apply();
    expect(updates.ready.value, isNull);
    expect(launched, hasLength(1));
  });

  test('busca na hora sem internet falha; fora do Windows não há instalador', () async {
    final offline = UpdateService(
      api: api,
      accessToken: () async => throw const SocketException('sem rede'),
      directory: Directory('${root.path}/updates'),
      databaseFile: File('${root.path}/data/farmaerp.db'),
      currentVersion: '1.0.0',
      platform: 'windows',
      publicKeys: [publicKey],
      installerCache: File('${root.path}/app/installer/Suri-PDV-Setup.exe'),
      launch: (installer, arguments) async => launched.add([installer, arguments]),
    );
    await offline.load();
    expect(await offline.checkNow(), UpdateCheck.failed);
    expect(await service(platform: 'linux').checkNow(), UpdateCheck.unsupported);
  });

  test('versão já baixada aparece no aviso ao abrir o PDV', () async {
    final content = List<int>.generate(2000, (i) => i % 5);
    api.offered = await release(content);
    api.content = content;
    await service().tick();
    final reopened = service();
    await reopened.load();
    expect(reopened.ready.value, '1.1.0');
  });

  test('arquivo adulterado ou assinatura de outra chave: apaga, informa e não tenta de novo', () async {
    final content = List<int>.generate(3000, (i) => i % 7);
    api.offered = await release(content);
    api.content = [...content]..[10] = 99;
    final updates = service();
    await updates.load();
    await updates.tick();
    expect(updates.hasReady, isFalse);
    expect(api.reports.single, {'id': 'r-1', 'status': 'failed', 'detail': 'Resumo (SHA-256) diferente do publicado.'});
    api.content = content;
    await updates.tick();
    expect(updates.hasReady, isFalse);

    api.offered = await release(content, id: 'r-2', badSignature: true);
    await updates.tick();
    expect(api.reports.last, {'id': 'r-2', 'status': 'failed', 'detail': 'Assinatura não confere.'});
    expect(Directory('${root.path}/updates/downloads').listSync(), isEmpty);
  });

  test('versão igual ou anterior à instalada é recusada, mesmo com assinatura válida', () async {
    expect(isNewerVersion('1.1.0', '1.0.9'), isTrue);
    expect(isNewerVersion('1.0.10', '1.0.9'), isTrue);
    expect(isNewerVersion('1.0.0', '1.0.0'), isFalse);
    expect(isNewerVersion('0.9.9', '1.0.0'), isFalse);
    expect(isNewerVersion('2.0.0-beta', '1.0.0'), isFalse);
    expect(isNewerVersion('2.0.0', 'dev'), isFalse);

    final content = utf8.encode('instalador antigo');
    api.content = content;
    final updates = service(version: '1.2.0');
    await updates.load();
    api.offered = await release(content, version: '1.1.0');
    await updates.tick();
    expect(updates.hasReady, isFalse);
    expect(api.ranges, isEmpty, reason: 'nem chega a baixar');
    expect(api.reports.single, {'id': 'r-1', 'status': 'failed', 'detail': 'Versão igual ou anterior à instalada.'});
    api.offered = await release(content, version: '1.2.0', id: 'r-2');
    await updates.tick();
    expect(updates.hasReady, isFalse);
    expect(api.reports.last['id'], 'r-2');
    // Recusada uma vez, não é perguntada de novo.
    await updates.tick();
    expect(api.reports, hasLength(2));
  });

  test('nome do instalador vindo da central não sai da pasta de downloads', () async {
    expect(installerFileName('Suri-PDV-Setup-1.1.0.exe', '1.1.0'), 'Suri-PDV-Setup-1.1.0.exe');
    expect(installerFileName(r'..\..\Startup\mal.exe', '1.1.0'), 'mal.exe');
    expect(installerFileName('../../etc/passwd', '1.1.0'), 'Suri-PDV-Setup-1.1.0.exe');
    expect(installerFileName('..', '1.1.0'), 'Suri-PDV-Setup-1.1.0.exe');
    expect(installerFileName('a..exe', '1.1.0'), 'Suri-PDV-Setup-1.1.0.exe');
    expect(installerFileName('script.bat', '1.1.0'), 'Suri-PDV-Setup-1.1.0.exe');
    expect(installerFileName('', '1.1.0'), 'Suri-PDV-Setup-1.1.0.exe');

    final content = utf8.encode('instalador 1.1.0');
    final good = await release(content);
    api.offered = AvailableRelease(
      id: good.id, app: good.app, platform: good.platform, version: good.version, fileName: '../../../fora/mal.bat',
      size: good.size, sha256: good.sha256, signature: good.signature,
    );
    api.content = content;
    final updates = service();
    await updates.load();
    await updates.tick();
    expect(updates.hasReady, isTrue);
    expect(File('${root.path}/updates/downloads/Suri-PDV-Setup-1.1.0.exe').existsSync(), isTrue);
    expect(Directory('${root.path}/fora').existsSync(), isFalse);
  });

  test('instalador alterado depois do download não é executado', () async {
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final updates = service();
    await updates.load();
    await updates.tick();
    expect(updates.hasReady, isTrue);
    File('${root.path}/updates/downloads/Suri-PDV-Setup-1.1.0.exe').writeAsStringSync('outro programa');
    await updates.apply();
    expect(launched, isEmpty);
    expect(updates.hasReady, isFalse);
    await updates.tick();
    expect(api.reports.last, {'id': 'r-1', 'status': 'failed', 'detail': 'O instalador baixado foi alterado antes de aplicar.'});
    expect(updates.hasReady, isFalse, reason: 'não baixa a mesma de novo');
  });

  test('instalador anterior alterado: a volta não executa nada', () async {
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final old = service();
    await old.load();
    await old.tick();
    await old.apply();
    launched.clear();
    File('${root.path}/updates/rollback/Suri-PDV-Setup-1.0.0.exe').writeAsStringSync('outro programa');
    final fresh = service(version: '1.1.0');
    await fresh.load();
    expect(await fresh.rollback(StateError('migração falhou')), isFalse);
    expect(launched, isEmpty);
  });

  test('em produção só valem as chaves da compilação, nunca as de homologação', () {
    expect(configuredUpdateKeys(environment: 'homologation', define: ''), builtInUpdatePublicKeys);
    expect(configuredUpdateKeys(environment: 'homologation', define: 'a, b'), ['a', 'b']);
    expect(configuredUpdateKeys(environment: 'production', define: ''), isEmpty);
    expect(configuredUpdateKeys(environment: 'production', define: 'chave-prod,${builtInUpdatePublicKeys.first}'), ['chave-prod']);
  });

  test('aplica: copia o banco e o instalador atual, abre o instalador sem perguntas', () async {
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final updates = service();
    await updates.load();
    await updates.tick();
    await updates.apply();
    expect(launched.single[1], silentInstallArguments);
    expect(File(launched.single[0] as String).readAsStringSync(), 'instalador 1.1.0');
    expect(File('${root.path}/updates/backup/1.0.0/farmaerp.db').readAsStringSync(), 'banco da versão 1.0.0');
    expect(File('${root.path}/updates/rollback/Suri-PDV-Setup-1.0.0.exe').readAsStringSync(), 'instalador 1.0.0');
    expect(updates.hasReady, isFalse);
  });

  test('versão nova abre o banco: aplicada e informada; limpa as cópias', () async {
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final old = service();
    await old.load();
    await old.tick();
    await old.apply();

    final fresh = service(version: '1.1.0');
    await fresh.load();
    expect(fresh.verifyingNewVersion, isTrue);
    await fresh.confirmApplied();
    expect(fresh.verifyingNewVersion, isFalse);
    api.offered = null;
    await fresh.tick();
    expect(api.reports.last, {'id': 'r-1', 'status': 'applied', 'detail': null});
    expect(Directory('${root.path}/updates/backup').existsSync(), isFalse);
  });

  test('versão nova não abre o banco: devolve a cópia, reinstala a anterior e não pega mais essa', () async {
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final old = service();
    await old.load();
    await old.tick();
    await old.apply();
    // A versão nova mexeu no banco antes de falhar.
    File('${root.path}/data/farmaerp.db').writeAsStringSync('banco estragado');

    final fresh = service(version: '1.1.0');
    await fresh.load();
    expect(await fresh.rollback(StateError('migração falhou')), isTrue);
    expect(File('${root.path}/data/farmaerp.db').readAsStringSync(), 'banco da versão 1.0.0');
    expect(File(launched.last[0] as String).readAsStringSync(), 'instalador 1.0.0');
    expect(launched.last[1], silentInstallArguments);

    // De volta na 1.0.0: informa e não baixa a 1.1.0 de novo.
    final back = service();
    await back.load();
    await back.tick();
    expect(api.reports.map((r) => r['status']), ['downloaded', 'rolled_back']);
    expect(back.hasReady, isFalse);
  });

  test('o instalador não concluiu: o PDV abre na versão antiga, informa e não insiste', () async {
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final old = service();
    await old.load();
    await old.tick();
    await old.apply();

    final again = service();
    await again.load();
    expect(again.verifyingNewVersion, isFalse);
    expect(await again.rollback(StateError('x')), isFalse);
    await again.tick();
    expect(api.reports.last['status'], 'failed');
    expect(again.hasReady, isFalse);
  });

  test('depois da sincronização, verifica se ainda não deu certo ou se passou o intervalo', () async {
    var ready = false;
    final updates = UpdateService(
      api: api,
      // Ao abrir, o terminal ainda não carregou a identidade: o token falha.
      accessToken: () async => ready ? 'token' : throw StateError('terminal ainda não pronto'),
      directory: Directory('${root.path}/updates'),
      databaseFile: File('${root.path}/data/farmaerp.db'),
      currentVersion: '1.0.0',
      platform: 'windows',
      publicKeys: [publicKey],
      installerCache: File('${root.path}/app/installer/Suri-PDV-Setup.exe'),
      launch: (installer, arguments) async => launched.add([installer, arguments]),
    );
    await updates.load();
    // Ao abrir, não pergunta antes da primeira sincronização (o acesso ainda não foi renovado).
    ready = true;
    updates.start();
    await Future<void>.delayed(Duration.zero);
    expect(api.checks, 0);
    updates.stop();
    ready = false;
    await updates.tick();
    expect(api.checks, 0);
    // Terminal pronto: a sincronização chama e a verificação acontece na hora.
    ready = true;
    await updates.tickIfDue();
    expect(api.checks, 1);
    // Dentro do intervalo, não repete; passado o intervalo, verifica de novo.
    await updates.tickIfDue();
    expect(api.checks, 1);
    await updates.tickIfDue(now: DateTime.now().add(const Duration(minutes: 31)));
    expect(api.checks, 2);
  });

  test('sem instalador anterior não há como voltar; fora do Windows nada acontece', () async {
    File('${root.path}/app/installer/Suri-PDV-Setup.exe').deleteSync();
    final content = utf8.encode('instalador 1.1.0');
    api.offered = await release(content);
    api.content = content;
    final old = service();
    await old.load();
    await old.tick();
    await old.apply();
    final fresh = service(version: '1.1.0');
    await fresh.load();
    expect(await fresh.rollback(StateError('x')), isFalse);
    expect(File('${root.path}/data/farmaerp.db').readAsStringSync(), 'banco da versão 1.0.0');

    final linux = service(platform: 'linux');
    await linux.load();
    await linux.tick();
    expect(linux.hasReady, isFalse);
  });

  test('Android: baixa o APK e pede a instalação; desistir mantém a versão esperando; instalada, informa', () async {
    final content = List<int>.generate(900, (i) => i % 251);
    api.offered = await release(content, platform: 'android');
    api.content = content;
    final updates = service(platform: 'android');
    await updates.load();
    expect(await updates.checkNow(), UpdateCheck.ready);
    await updates.apply();
    expect(launched.single.first, endsWith('suri-pdv-1.1.0.apk'));
    expect(launched.single.last, isEmpty);
    // O banco não é copiado nem fechado: o PDV segue aberto até a pessoa confirmar.
    expect(Directory('${root.path}/updates/backup').existsSync(), isFalse);
    expect(updates.readyVersion, '1.1.0');

    // A pessoa desistiu: abre na versão antiga, sem recusar a versão nem informar falha.
    final again = service(platform: 'android');
    await again.load();
    expect(again.readyVersion, '1.1.0');
    expect(again.verifyingNewVersion, isFalse);
    await again.apply();
    expect(launched, hasLength(2));

    // Confirmou: a versão nova abre, limpa o arquivo e informa a central.
    final updated = service(version: '1.1.0', platform: 'android');
    await updated.load();
    expect(updated.readyVersion, isNull);
    expect(updated.verifyingNewVersion, isTrue);
    await updated.confirmApplied();
    api.offered = null;
    await updated.tick();
    expect(api.reports.map((r) => r['status']), ['downloaded', 'applied']);
    expect(Directory('${root.path}/updates/downloads').existsSync(), isFalse);
  });

  test('Android: não recebe o instalador do Windows; banco que não abre é informado, sem volta automática', () async {
    final content = List<int>.generate(300, (i) => i % 251);
    api.offered = await release(content);
    api.content = content;
    final updates = service(platform: 'android');
    await updates.load();
    await updates.tick();
    expect(updates.hasReady, isFalse);
    expect(api.reports.single['status'], 'failed');

    api.offered = await release(content, platform: 'android', id: 'r-2');
    await updates.tick();
    await updates.apply();
    final updated = service(version: '1.1.0', platform: 'android');
    await updated.load();
    expect(await updated.rollback(StateError('banco')), isFalse);
    expect(launched, hasLength(1));
    expect(File('${root.path}/data/farmaerp.db').readAsStringSync(), 'banco da versão 1.0.0');
  });
}
