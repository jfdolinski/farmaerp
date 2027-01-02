import 'package:flutter/services.dart';

import 'counting.dart';

/// Câmera e memória do celular.
abstract class Device {
  /// Próximo quadro da câmera. Abre a câmera (e pede a permissão) na primeira vez.
  Future<Frame> nextFrame();

  Future<String?> load();

  Future<void> save(String value);
}

class AndroidDevice implements Device {
  static const _channel = MethodChannel('suri/door_counter');

  @override
  Future<Frame> nextFrame() async {
    final data = (await _channel.invokeMapMethod<String, Object>('frame'))!;
    return Frame(data['width']! as int, data['height']! as int, data['rgba']! as Uint8List);
  }

  @override
  Future<String?> load() => _channel.invokeMethod<String>('load');

  @override
  Future<void> save(String value) => _channel.invokeMethod<void>('save', value);
}
