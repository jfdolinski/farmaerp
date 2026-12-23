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

  test('o Android entrega ao app o QR Code de vínculo, e só ele', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('<data android:scheme="suriequipe" android:host="app" android:pathPrefix="/vincular"/>'));
    expect(manifest, contains('android.intent.category.BROWSABLE'));
    expect(manifest, contains('android:name="flutter_deeplinking_enabled" android:value="true"'));
    // Nenhum endereço da internet abre o app: só o do vínculo.
    expect(manifest, isNot(contains('android:scheme="http')));
  });

  test('a câmera está liberada para ler o código de barras das notas', () {
    expect(File('android/app/src/main/AndroidManifest.xml').readAsStringSync(), contains('android.permission.CAMERA'));
  });

  test('o microfone está liberado para o áudio do suporte', () {
    expect(File('android/app/src/main/AndroidManifest.xml').readAsStringSync(), contains('android.permission.RECORD_AUDIO'));
  });

  test('os avisos com o app fechado têm a permissão, o ícone e a cor declarados', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android.permission.POST_NOTIFICATIONS'));
    expect(manifest, contains('com.google.firebase.messaging.default_notification_icon'));
    expect(File('android/app/src/main/res/drawable/ic_notification.xml').existsSync(), isTrue);
    expect(File('android/app/src/main/res/values/colors.xml').readAsStringSync(), contains('name="notification"'));
    // A configuração do Firebase vem no build: o arquivo do projeto não fica no repositório.
    expect(File('android/app/google-services.json').existsSync(), isFalse);
  });

  test('o alerta tem som próprio e vibração, no mesmo canal que a API usa', () {
    const main = 'android/app/src/main';
    final manifest = File('$main/AndroidManifest.xml').readAsStringSync();
    final kotlin = File('$main/kotlin/br/com/farmaerp/staff_app/StaffApplication.kt').readAsStringSync();
    final channel = RegExp(r'CHANNEL = "([^"]+)"').firstMatch(kotlin)!.group(1)!;
    expect(manifest, contains('android:name=".StaffApplication"'));
    expect(manifest, contains('android.permission.VIBRATE'));
    expect(manifest, contains('default_notification_channel_id" android:value="$channel"'));
    expect(File('../api/src/push/fcm.ts').readAsStringSync(), contains("ALERT_CHANNEL = '$channel'"));
    expect(File('$main/res/raw/suri_alert.wav').existsSync(), isTrue);
    // O som é achado pelo nome: sem a regra, o build de produção o descartaria.
    expect(File('$main/res/raw/keep.xml').readAsStringSync(), contains('@raw/suri_alert'));
  });

  test('a chamada com o suporte troca entre o fone e o viva-voz', () {
    expect(File('android/app/src/main/AndroidManifest.xml').readAsStringSync(), contains('android.permission.MODIFY_AUDIO_SETTINGS'));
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
