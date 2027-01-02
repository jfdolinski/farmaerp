import 'package:flutter/services.dart';

import 'counting.dart';

/// Câmera e memória do celular.
abstract class Device {
  /// Próximo quadro da câmera. Abre a câmera (e pede a permissão) na primeira vez.
  /// [front]: a câmera da frente.
  Future<Frame> nextFrame({bool front = false});

  Future<String?> load();

  Future<void> save(String value);

  /// Brilho da tela no mínimo (true) ou o normal do celular.
  Future<void> dim(bool value);
}

class AndroidDevice implements Device {
  static const _channel = MethodChannel('suri/door_counter');

  @override
  Future<Frame> nextFrame({bool front = false}) async {
    final data = (await _channel.invokeMapMethod<String, Object>('frame', front))!;
    return Frame(data['width']! as int, data['height']! as int, data['rgba']! as Uint8List);
  }

  @override
  Future<String?> load() => _channel.invokeMethod<String>('load');

  @override
  Future<void> save(String value) => _channel.invokeMethod<void>('save', value);

  @override
  Future<void> dim(bool value) => _channel.invokeMethod<void>('dim', value);
}
