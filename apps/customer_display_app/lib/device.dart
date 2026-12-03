import 'dart:convert';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const _channel = MethodChannel('customer_display/device');

/// Abre a câmera e devolve o texto do QR Code, ou null se a pessoa voltou. Sem câmera ou sem
/// permissão, lança [PlatformException].
Future<String?> scanPairingCode() => _channel.invokeMethod<String>('scan');

/// O que o app pede ao Android para se atualizar, fechar, tocar e vibrar.
class DeviceApp {
  const DeviceApp();

  Future<String> version() async => await _channel.invokeMethod<String>('version') ?? '';
  Future<String> cacheDir() async => await _channel.invokeMethod<String>('cacheDir') ?? '';

  /// Entrega o APK ao instalador do Android, que só aceita a mesma assinatura. Sem a permissão, abre a
  /// tela dela e lança [PlatformException] com o código "permission".
  Future<void> install(String path) => _channel.invokeMethod<void>('install', path);
  Future<void> close() => _channel.invokeMethod<void>('close');

  /// Som e vibração de cada toque na tela (sem motor de vibração, só o som).
  Future<void> tap() => _channel.invokeMethod<void>('tap');
  Future<void> saleDoneSound() => _channel.invokeMethod<void>('saleDone');
  Future<void> cashierOpenSound() => _channel.invokeMethod<void>('cashierOpen');
}

/// Caixa guardado no cofre do Android (Keystore). É a única coisa que o tablet guarda: nada do cliente.
class SecureLinkStore implements LinkStore {
  static const _name = 'customer_display_links';
  final _storage = const FlutterSecureStorage();

  @override
  Future<List<DisplayLink>> load() async => decodeLinks(await _storage.read(key: _name));

  @override
  Future<void> save(List<DisplayLink> links) =>
      _storage.write(key: _name, value: jsonEncode([for (final link in links) link.toJson()]));
}

/// Conteúdo estragado vale como "sem caixa": o tablet pede para parear de novo em vez de travar.
List<DisplayLink> decodeLinks(String? text) {
  if (text == null) return [];
  try {
    return [for (final link in jsonDecode(text) as List) DisplayLink.fromJson(link as Map<String, dynamic>)];
  } catch (_) {
    return [];
  }
}
