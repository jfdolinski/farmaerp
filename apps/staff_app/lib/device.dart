import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:uuid/uuid.dart';

/// Digital ou rosto do próprio celular. Quem confere é o Android; o app só recebe sim ou não.
abstract class Biometrics {
  /// O celular tem digital ou rosto cadastrado e pronto para uso?
  Future<bool> available();

  /// Pede a digital ou o rosto, mostrando [reason]. Devolve se a pessoa foi reconhecida.
  Future<bool> confirm(String reason);
}

class PhoneBiometrics implements Biometrics {
  final _auth = LocalAuthentication();

  @override
  Future<bool> available() async {
    try {
      return await _auth.isDeviceSupported() && (await _auth.getAvailableBiometrics()).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> confirm(String reason) async {
    try {
      // Só biometria: o PIN ou o desenho da tela de bloqueio não valem como digital.
      return await _auth.authenticate(localizedReason: reason, biometricOnly: true);
    } catch (_) {
      // Cancelou, errou demais ou o sensor falhou: não reconhecido.
      return false;
    }
  }
}

/// Aparelho autorizado a liberar: de quem é, o id na central e a chave que só este celular tem.
typedef DeviceKey = ({String userId, String id, String key});

/// Onde a chave do aparelho fica guardada.
abstract class DeviceStore {
  Future<DeviceKey?> read();
  Future<void> write(DeviceKey device);
  Future<void> clear();
}

/// Cofre do Android (Keystore).
class SecureDeviceStore implements DeviceStore {
  static const _key = 'staff_device';
  final _storage = const FlutterSecureStorage();

  @override
  Future<DeviceKey?> read() async {
    try {
      final text = await _storage.read(key: _key);
      if (text == null) return null;
      final json = jsonDecode(text) as Map<String, dynamic>;
      return (userId: json['userId'] as String, id: json['id'] as String, key: json['key'] as String);
    } catch (_) {
      // Cofre estragado vale como "aparelho não autorizado": a pessoa ativa de novo.
      return null;
    }
  }

  @override
  Future<void> write(DeviceKey device) =>
      _storage.write(key: _key, value: jsonEncode({'userId': device.userId, 'id': device.id, 'key': device.key}));

  @override
  Future<void> clear() => _storage.delete(key: _key);
}

/// Id novo para o aparelho (UUID v7, como todas as chaves da central).
String newDeviceId() => const Uuid().v7();

/// Chave nova do aparelho: 32 bytes aleatórios.
String newDeviceKey() {
  final random = Random.secure();
  return base64Url.encode([for (var i = 0; i < 32; i++) random.nextInt(256)]).replaceAll('=', '');
}

/// Chama a atenção quando chega um pedido de liberação com o app aberto.
abstract class Alerter {
  void alert();

  /// Para o som e a vibração.
  void stop();
}

/// Parte Android do alerta (StaffApplication.kt): som, vibração e a situação das notificações.
const alertChannel = MethodChannel('br.com.farmaerp.staff_app/alert');

/// Som próprio do Suri e vibração longa, os mesmos da notificação. Respeita o silencioso do celular.
class PhoneAlerter implements Alerter {
  @override
  void alert() => alertChannel.invokeMethod<void>('play').ignore();

  @override
  void stop() => alertChannel.invokeMethod<void>('stop').ignore();
}

class SilentAlerter implements Alerter {
  const SilentAlerter();

  @override
  void alert() {}

  @override
  void stop() {}
}
