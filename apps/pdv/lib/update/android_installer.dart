import 'package:flutter/services.dart';

/// Abre a instalação do Android para o APK baixado e conferido (ver MainActivity.kt). O Android confere
/// a chave do aplicativo e sempre pede a confirmação da pessoa.
Future<void> openAndroidInstaller(String path) =>
    const MethodChannel('br.com.farmaerp.farmaerp_pdv/update').invokeMethod<void>('install', {'path': path});
