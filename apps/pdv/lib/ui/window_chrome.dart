import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Barra de título da janela no tema do PDV: a cor do terminal, como a barra de cima da tela.
/// Só no Windows (a janela pinta a barra pelo canal "farmaerp/window"; no Windows antigo o pedido é
/// ignorado). Pede só quando a cor muda.
abstract final class WindowChrome {
  static const _channel = MethodChannel('farmaerp/window');
  static (int, int)? _last;

  /// Pinta depois do quadro atual (pode ser chamado do build).
  static void paint(Color caption, Color text) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    final colors = (caption.toARGB32(), text.toARGB32());
    if (colors == _last) return;
    _last = colors;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await _channel.invokeMethod<void>('setCaptionColors', {'caption': colors.$1, 'text': colors.$2});
      } on MissingPluginException {
        // Janela sem o canal (testes, outra plataforma): fica a barra padrão.
      } on PlatformException {
        // Pedido recusado pela janela: fica a barra padrão.
      }
    });
  }
}
