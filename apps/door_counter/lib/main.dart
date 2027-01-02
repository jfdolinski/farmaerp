import 'package:flutter/material.dart';

import 'app.dart';
import 'central.dart';
import 'detector.dart';
import 'device.dart';
import 'updater.dart';

/// Endereço da central e versão, gravados quando o APK é gerado. Sem eles, o app não procura atualização nem liga ao Suri web.
const _apiUrl = String.fromEnvironment('API_URL');
const _version = String.fromEnvironment('APP_VERSION');

void main() => runApp(
  CounterApp(
    device: AndroidDevice(),
    openDetector: YoloxDetector.open,
    openPose: RtmPoseReader.open,
    version: _version,
    central: _apiUrl.isEmpty || _version.isEmpty ? null : HttpCentral(baseUrl: _apiUrl, version: _version),
    updater: _apiUrl.isEmpty || _version.isEmpty ? null : AndroidUpdater(baseUrl: _apiUrl, version: _version),
  ),
);
