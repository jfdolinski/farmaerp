import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/errors.dart';

void main() {
  test('a identidade do app não muda (com outra, a loja de aplicativos trata como outro app)', () {
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();
    expect(gradle, contains('applicationId = "br.com.farmaerp.staff_app"'));
  });

  test('o app tem internet, o nome certo e não faz cópia de segurança da sessão', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android.permission.INTERNET'));
    expect(manifest, contains('android:label="Suri Equipe"'));
    expect(manifest, contains('android:allowBackup="false"'));
  });

  test('o Android está preparado para a digital e o rosto', () {
    // Exigências do local_auth: permissão, FragmentActivity e tema AppCompat na abertura.
    expect(File('android/app/src/main/AndroidManifest.xml').readAsStringSync(), contains('android.permission.USE_BIOMETRIC'));
    expect(File('android/app/src/main/kotlin/br/com/farmaerp/staff_app/MainActivity.kt').readAsStringSync(), contains('FlutterFragmentActivity()'));
    for (final file in ['values', 'values-night']) {
      expect(File('android/app/src/main/res/$file/styles.xml').readAsStringSync(), contains('name="LaunchTheme" parent="Theme.AppCompat.'));
    }
  });

  test('a localização é pedida só em uso, sem acompanhamento em segundo plano', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android.permission.ACCESS_FINE_LOCATION'));
    expect(manifest, isNot(contains('ACCESS_BACKGROUND_LOCATION')));
  });

  test('as mensagens que o app monta sozinho são as do catálogo de erros', () {
    final catalog = jsonDecode(File('../../packages/error-catalog/catalog.json').readAsStringSync()) as Map<String, dynamic>;
    for (final failure in AppFailure.local) {
      final entry = catalog[failure.code] as Map<String, dynamic>;
      expect([failure.message, failure.action], [entry['message'], entry['action']], reason: failure.code);
    }
  });
}
