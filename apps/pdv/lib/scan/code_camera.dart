import 'package:flutter/widgets.dart';

/// Uma câmera do aparelho: `id` é o que fica guardado como escolha; `label` é o que a pessoa lê.
typedef CameraOption = ({String id, String label});

/// Câmera lendo códigos de barras e QR Code. A imagem fica só na memória: nada é gravado nem enviado.
/// Os testes trocam por um dublê.
abstract class CodeCamera {
  /// Câmeras que a pessoa pode usar. Vazio: o aparelho não tem câmera.
  Future<List<CameraOption>> cameras();

  /// Imagem ao vivo da câmera [id]. Chama [onCode] a cada leitura (pode repetir o mesmo código) e
  /// [onFailure] quando a câmera não abre ou para de responder.
  Widget view({required String id, required ValueChanged<String> onCode, required VoidCallback onFailure});

  /// Sinal de que leu.
  void signalRead();

  /// A janela da câmera fechou, com ou sem leitura.
  void closed();
}

/// Leitura pela câmera disponível para as telas: a câmera do aparelho e a escolha guardada nele.
class CodeCameraScope extends InheritedWidget {
  const CodeCameraScope({
    super.key,
    required this.camera,
    required this.savedChoice,
    required this.onChoice,
    this.onFailure,
    required super.child,
  });

  /// Onde a escolha da câmera fica guardada no aparelho.
  static const setting = 'scan_camera';

  final CodeCamera camera;
  final String? Function() savedChoice;
  final ValueChanged<String> onChoice;

  /// Para o log: o código do erro mostrado.
  final ValueChanged<String>? onFailure;

  static CodeCameraScope? maybeOf(BuildContext context) => context.getInheritedWidgetOfExactType<CodeCameraScope>();

  @override
  bool updateShouldNotify(CodeCameraScope oldWidget) => false;
}
