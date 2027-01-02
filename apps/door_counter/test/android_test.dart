import 'dart:convert';
import 'dart:io';

import 'package:door_counter_app/errors.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a identidade do app não muda', () {
    expect(File('android/app/build.gradle.kts').readAsStringSync(), contains('applicationId = "br.com.farmaerp.door_counter"'));
  });

  test('só a câmera: sem internet, a imagem não tem como sair do celular', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('<uses-permission android:name="android.permission.CAMERA"/>'));
    expect(manifest, contains('<uses-permission android:name="android.permission.INTERNET" tools:node="remove"/>'));
    expect('uses-permission'.allMatches(manifest).length, 2);
    expect(manifest, contains('android:allowBackup="false"'));
  });

  test('o modelo é o arquivo oficial, com a licença junto', () {
    // yolox_nano.onnx da versão 0.1.1rc0 de github.com/Megvii-BaseDetection/YOLOX.
    expect(File('assets/model/yolox_nano.onnx').lengthSync(), 3659407);
    expect(File('assets/model/YOLOX-LICENSE.txt').readAsStringSync(), contains('Apache License'));
  });

  test('as mensagens são as do catálogo de erros', () {
    final catalog = jsonDecode(File('../../packages/error-catalog/catalog.json').readAsStringSync()) as Map<String, dynamic>;
    for (final error in CounterError.values) {
      final entry = catalog[error.code] as Map<String, dynamic>;
      expect([error.message, error.action], [entry['message'], entry['action']], reason: error.code);
    }
  });
}
