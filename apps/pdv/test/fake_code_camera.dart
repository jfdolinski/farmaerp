import 'package:farmaerp_pdv/scan/code_camera.dart';
import 'package:flutter/widgets.dart';

/// Câmera de mentira: o teste diz quais câmeras existem e o que elas leem.
class FakeCodeCamera implements CodeCamera {
  FakeCodeCamera([this.found = const [(id: 'back', label: 'Traseira'), (id: 'front', label: 'Frontal')]]);

  List<CameraOption> found;
  int signals = 0;
  int closes = 0;

  /// Câmera na tela agora.
  String? showing;
  late ValueChanged<String> read;
  late VoidCallback fail;

  @override
  Future<List<CameraOption>> cameras() async => found;

  @override
  Widget view({required String id, required ValueChanged<String> onCode, required VoidCallback onFailure}) {
    showing = id;
    read = onCode;
    fail = onFailure;
    return const SizedBox.expand(key: Key('fake-camera'));
  }

  @override
  void signalRead() => signals += 1;

  @override
  void closed() => closes += 1;
}
