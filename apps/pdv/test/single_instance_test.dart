import 'dart:convert';
import 'dart:io';

import 'package:farmaerp_pdv/core/single_instance.dart';
import 'package:flutter_test/flutter_test.dart';

// Duas janelas de verdade são dois processos: a trava é do sistema operacional.
void main() {
  late Directory directory;
  final open = <Process>[];

  setUp(() => directory = Directory.systemTemp.createTempSync('suri-trava-'));
  tearDown(() async {
    for (final process in open) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
    open.clear();
    // O Windows demora um instante para soltar o arquivo de quem acabou de fechar.
    for (var i = 0; ; i++) {
      try {
        directory.deleteSync(recursive: true);
        break;
      } on FileSystemException {
        if (i == 50) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<(Process, String)> start({int wait = 0, String? profile}) async {
    final root = Platform.environment['FLUTTER_ROOT']!;
    final dart = '$root/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}';
    final process = await Process.start(dart, [
      '--packages=.dart_tool/package_config.json',
      'test/support/hold_lock.dart',
      directory.path,
      '$wait',
      ?profile,
    ]);
    open.add(process);
    final line = await process.stdout.transform(utf8.decoder).transform(const LineSplitter()).first;
    return (process, line);
  }

  for (final profile in ['cashier', 'self_service', null]) {
    test('perfil $profile: a segunda janela não abre', () async {
      expect((await start(profile: profile)).$2, 'first');
      expect((await start()).$2, 'blocked');
    });
  }

  test('orçamento: abre outras janelas, e só a primeira muda o perfil gravado', () async {
    expect((await start(profile: 'quote')).$2, 'first');
    expect((await start(profile: 'cashier')).$2, 'another');
    expect((await start()).$2, 'another');
  });

  test('o perfil mudou para caixa: vale na próxima abertura', () async {
    final (first, _) = await start(profile: 'quote');
    first.kill(ProcessSignal.sigkill);
    await first.exitCode;
    expect((await start(profile: 'cashier')).$2, 'first');
    expect((await start()).$2, 'blocked');
  });

  test('o PDV caiu: a trava se solta e ele abre de novo', () async {
    final (first, _) = await start(profile: 'cashier');
    first.kill(ProcessSignal.sigkill);
    await first.exitCode;
    expect((await start()).$2, 'first');
  });

  test('atualização: espera a janela anterior terminar de fechar', () async {
    final (first, _) = await start(profile: 'cashier');
    final second = start(wait: 20000);
    // Só fecha a primeira depois que a segunda já está tentando.
    await Future<void>.delayed(const Duration(seconds: 2));
    first.kill(ProcessSignal.sigkill);
    expect((await second).$2, 'first');
  });

  test('falha que não é a trava nunca impede o caixa de abrir', () async {
    // Um arquivo no lugar da pasta de dados.
    final file = File('${directory.path}/arquivo')..writeAsStringSync('x');
    expect(await SingleInstance(Directory(file.path)).open(wait: Duration.zero), OpenDecision.first);
  });
}
