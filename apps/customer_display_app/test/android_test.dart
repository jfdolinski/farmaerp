import 'dart:convert';
import 'dart:io';

import 'package:customer_display_app/errors.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a identidade do app não muda (com outra, o Android instala outro app, sem o pareamento)', () {
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();
    expect(gradle, contains('applicationId = "br.com.farmaerp.customer_display"'));
    // A partir do 37 o Android pede permissão para a rede local, que o app ainda não pede.
    expect(gradle, contains('targetSdk = 36'));
  });

  test('o app final tem rede e câmera, e não faz cópia de segurança da chave', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android.permission.INTERNET'));
    expect(manifest, contains('android.permission.CAMERA'));
    expect(manifest, contains('android.permission.REQUEST_INSTALL_PACKAGES'));
    expect(manifest, contains('android.permission.VIBRATE'));
    expect(manifest, contains('android:allowBackup="false"'));
  });

  test('as mensagens são as do catálogo de erros', () {
    final catalog = jsonDecode(File('../../packages/error-catalog/catalog.json').readAsStringSync()) as Map<String, dynamic>;
    for (final error in DisplayError.values) {
      final entry = catalog[error.code] as Map<String, dynamic>;
      expect([error.message, error.action], [entry['message'], entry['action']], reason: error.code);
    }
  });
}
