import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:door_counter_app/updater.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final apk = utf8.encode('arquivo da versão nova');
  late Directory directory;
  late List<String> asked;
  late List<int> served;
  late String latest;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('suri-contador');
    asked = [];
    served = apk;
    latest = '0.1.10';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('suri/door_counter'),
      (call) async => call.method == 'updateDirectory' ? directory.path : null,
    );
  });
  tearDown(() => directory.deleteSync(recursive: true));

  AndroidUpdater updater({String version = '0.1.9'}) => AndroidUpdater(
    baseUrl: 'https://central.teste',
    version: version,
    client: MockClient((request) async {
      asked.add(request.url.path);
      if (request.url.path == '/suri-contador') return http.Response.bytes(served, 200);
      return http.Response(jsonEncode({'version': latest, 'size': apk.length, 'sha256': sha256.convert(apk).toString()}), 200);
    }),
  );

  test('baixa a versão mais nova, confere e não baixa de novo; sobra antiga sai', () async {
    File('${directory.path}/suri-contador-0.1.5.apk').writeAsStringSync('velho');
    final ready = await updater().fetch();
    expect(ready?.version, '0.1.10');
    expect(File(ready!.path).readAsBytesSync(), apk);
    expect(directory.listSync(), hasLength(1));
    expect((await updater().fetch())?.path, ready.path);
    expect(asked, ['/suri-contador/versao', '/suri-contador', '/suri-contador/versao']);
  });

  test('arquivo diferente do publicado é jogado fora', () async {
    served = utf8.encode('arquivo da versão ruim');
    expect(await updater().fetch(), isNull);
    expect(directory.listSync(), isEmpty);
  });

  test('mesma versão, mais antiga ou número estranho: nem baixa', () async {
    expect(await updater(version: '0.1.10').fetch(), isNull);
    expect(await updater(version: '0.2.0').fetch(), isNull);
    latest = '../../9.9.9';
    expect(await updater().fetch(), isNull);
    expect(asked, isNot(contains('/suri-contador')));
  });
}
