import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/screens.dart';

import 'fakes.dart';

// Suri Equipe: atualização pelo próprio app e leitura do QR Code de vínculo de "Minha conta".

void main() {
  late FakeApi api;
  late FakeUpdater updater;
  late MemoryStore store;
  late AppController controller;
  void Function(String code)? scan;

  Future<void> open(WidgetTester tester, {String? token, String version = '0.1.0'}) async {
    store = MemoryStore(token);
    controller = AppController(
      api: api,
      store: store,
      version: version,
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      updater: updater,
      qrScanner: (context, onCode) {
        scan = onCode;
        return const Text('câmera de teste');
      },
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
  }

  setUp(() {
    api = FakeApi();
    updater = FakeUpdater();
    scan = null;
  });

  testWidgets('versão nova liberada: baixa sozinho e oferece instalar no início, sem perder a sessão', (tester) async {
    api.release = (version: '0.1.7', size: 10, sha256: 'ab');
    await open(tester, token: 'token-0');
    expect(updater.downloads, ['0.1.7']);
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
    expect(find.text('Versão 0.1.7 pronta para instalar'), findsOneWidget);
    await tester.tap(find.byKey(const Key('update-install')));
    await tester.pumpAndSettle();
    expect(updater.installs, ['/cache/update/suri-equipe-0.1.7.apk']);
    expect(store.token, 'token-0');
    // O Android não abriu a instalação: o aviso diz o que fazer.
    updater.installError = AppFailure.updateInstallFailed;
    await tester.tap(find.byKey(const Key('update-install')));
    await tester.pumpAndSettle();
    expect(find.text('O celular não abriu a instalação da atualização.'), findsOneWidget);
  });

  testWidgets('mesma versão, versão mais antiga, nenhuma liberada ou falha na consulta: nada aparece', (tester) async {
    for (final release in [(version: '0.1.0', size: 1, sha256: 'a'), (version: '0.0.9', size: 1, sha256: 'a'), null]) {
      api.release = release;
      await open(tester, token: 'token-0');
      expect(find.byKey(const Key('update-banner')), findsNothing);
    }
    api.releaseError = AppFailure.unavailable;
    await open(tester, token: 'token-0');
    expect(find.byKey(const Key('update-banner')), findsNothing);
    // Download que falhou não incomoda: fica para a próxima abertura.
    api.releaseError = null;
    api.release = (version: '0.2.0', size: 1, sha256: 'a');
    updater.downloadError = AppFailure.updateDownloadFailed;
    await open(tester, token: 'token-0');
    expect(find.byKey(const Key('update-banner')), findsNothing);
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
    expect(updater.downloads, isEmpty);
  });

  testWidgets('abaixo da versão mínima: o botão baixa e abre a instalação; a falha do download aparece', (tester) async {
    api.min = '0.2.0';
    api.release = (version: '0.2.0', size: 10, sha256: 'ab');
    updater.downloadError = AppFailure.updateDownloadFailed;
    await open(tester, token: 'token-0');
    expect(find.text('Este app precisa ser atualizado.'), findsOneWidget);
    expect(find.byKey(const Key('home-greeting')), findsNothing);
    await tester.tap(find.byKey(const Key('update-now')));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível baixar a atualização do app.'), findsOneWidget);
    expect(updater.installs, isEmpty);
    updater.downloadError = null;
    await tester.tap(find.byKey(const Key('update-now')));
    await tester.pumpAndSettle();
    expect(updater.installs, ['/cache/update/suri-equipe-0.2.0.apk']);
    expect(find.text('Não foi possível baixar a atualização do app.'), findsNothing);
  });

  test('o código de vínculo sai do endereço do QR Code ou do próprio código', () {
    expect(linkCodeOf('https://retaguarda.exemplo.com/app-equipe/vincular?codigo=K7QM2XRP'), 'K7QM2XRP');
    expect(linkCodeOf('suriequipe://app/vincular?codigo=k7qm-2xrp'), 'K7QM2XRP');
    expect(linkCodeOf(' k7qm-2xrp '), 'K7QM2XRP');
    expect(linkCodeOf('https://exemplo.com/outra?codigo=K7QM2XRP'), isNull);
    expect(linkCodeOf('7891234567895'), isNull);
    expect(linkCodeOf('https://retaguarda.exemplo.com/app-equipe/vincular'), isNull);
  });

  testWidgets('lê o QR Code de Minha conta pela câmera do app e entra; outro QR Code avisa', (tester) async {
    await open(tester);
    await tester.ensureVisible(find.byKey(const Key('login-code-toggle')));
    await tester.tap(find.byKey(const Key('login-code-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('câmera de teste'), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('login-qr')));
    await tester.tap(find.byKey(const Key('login-qr')));
    await tester.pumpAndSettle();
    expect(find.text('câmera de teste'), findsOneWidget);
    scan!('https://exemplo.com/qualquer');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('login-qr-note')), findsOneWidget);
    expect(find.text('câmera de teste'), findsNothing);
    expect(api.calls.where((call) => call.startsWith('link')), isEmpty);
    await tester.ensureVisible(find.byKey(const Key('login-qr')));
    await tester.tap(find.byKey(const Key('login-qr')));
    await tester.pumpAndSettle();
    scan!('https://retaguarda.exemplo.com/app-equipe/vincular?codigo=K7QM2XRP');
    await tester.pumpAndSettle();
    expect(api.calls, contains('link K7QM2XRP'));
    expect(store.token, 'token-link');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
  });
}
