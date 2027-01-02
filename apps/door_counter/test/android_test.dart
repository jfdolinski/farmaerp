import 'dart:convert';
import 'dart:io';

import 'package:door_counter_app/errors.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a identidade do app não muda', () {
    expect(File('android/app/build.gradle.kts').readAsStringSync(), contains('applicationId = "br.com.farmaerp.door_counter"'));
  });

  test('a internet serve só para a atualização e os números: a imagem não sai do celular', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(
      [for (final match in RegExp(r'uses-permission android:name="android\.permission\.(\w+)"').allMatches(manifest)) match[1]],
      ['CAMERA', 'INTERNET', 'REQUEST_INSTALL_PACKAGES'],
    );
    expect(manifest, contains('android:allowBackup="false"'));
    for (final file in Directory('lib').listSync().whereType<File>()) {
      final text = file.readAsStringSync();
      final network = RegExp(r'package:http|HttpClient|Socket|Uri\.').hasMatch(text);
      expect(network, file.path.endsWith('updater.dart') || file.path.endsWith('central.dart'), reason: file.path);
      // Quem usa a internet não conhece os quadros da câmera.
      if (network) expect(text, isNot(matches(RegExp(r"Frame|counting\.dart|device\.dart|'frame'|rgba"))));
    }
  });

  test('os modelos são os arquivos oficiais, com a licença junto', () {
    // yolox_nano.onnx da versão 0.1.1rc0 de github.com/Megvii-BaseDetection/YOLOX.
    expect(File('assets/model/yolox_nano.onnx').lengthSync(), 3659407);
    expect(File('assets/model/YOLOX-LICENSE.txt').readAsStringSync(), contains('Apache License'));
    // end2end.onnx do rtmpose-t_simcc-body7_pt-body7_420e-256x192 (download.openmmlab.com, projeto MMPose).
    expect(File('assets/model/rtmpose_t.onnx').lengthSync(), 13350364);
    expect(File('assets/model/RTMPOSE-LICENSE.txt').readAsStringSync(), contains('Apache License'));
  });

  test('as mensagens são as do catálogo de erros', () {
    final catalog = jsonDecode(File('../../packages/error-catalog/catalog.json').readAsStringSync()) as Map<String, dynamic>;
    for (final error in CounterError.values) {
      final entry = catalog[error.code] as Map<String, dynamic>;
      expect([error.message, error.action], [entry['message'], entry['action']], reason: error.code);
    }
  });
}
