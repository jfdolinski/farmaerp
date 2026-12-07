import 'package:flutter/material.dart';

import 'api.dart';
import 'app.dart';
import 'device.dart';
import 'location.dart';
import 'media.dart';
import 'session.dart';
import 'updater.dart';

/// Endereço da central: definido no build (--dart-define=API_URL=...).
const _apiUrl = String.fromEnvironment('API_URL', defaultValue: 'http://10.0.2.2:3001');

/// Versão do app, a mesma do pubspec, informada no build (--dart-define=APP_VERSION=...).
const _appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '0.1.0');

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
    ),
  ));
}
