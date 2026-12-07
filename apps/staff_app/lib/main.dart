import 'package:flutter/material.dart';

import 'api.dart';
import 'app.dart';
import 'calls.dart';
import 'device.dart';
import 'location.dart';
import 'media.dart';
import 'push.dart';
import 'session.dart';
import 'updater.dart';

/// Endereço da central: definido no build (--dart-define=API_URL=...).
const _apiUrl = String.fromEnvironment('API_URL', defaultValue: 'http://10.0.2.2:3001');

/// Versão do app, a mesma do pubspec, informada no build (--dart-define=APP_VERSION=...).
const _appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '0.1.0');

/// Projeto do Firebase que entrega os avisos com o app fechado: valores do google-services.json,
/// informados no build. Sem eles, o app funciona sem os avisos.
const _firebaseApiKey = String.fromEnvironment('FIREBASE_API_KEY');
const _firebaseAppId = String.fromEnvironment('FIREBASE_APP_ID');
const _firebaseSenderId = String.fromEnvironment('FIREBASE_SENDER_ID');
const _firebaseProjectId = String.fromEnvironment('FIREBASE_PROJECT_ID');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(StaffApp(
    controller: AppController(
      api: HttpStaffApi(baseUrl: _apiUrl),
      store: SecureSessionStore(),
      version: _appVersion,
      devices: SecureDeviceStore(),
      biometrics: PhoneBiometrics(),
      locator: PhoneLocator(),
      alerter: PhoneAlerter(),
      updater: AndroidUpdater(baseUrl: _apiUrl),
      media: DeviceMedia(),
      callEngine: WebRtcCallEngine.new,
      push: FirebasePush(apiKey: _firebaseApiKey, appId: _firebaseAppId, senderId: _firebaseSenderId, projectId: _firebaseProjectId),
    ),
  ));
}
