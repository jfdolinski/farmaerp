import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Teclado da tela só quando a pessoa pede (Android). O PDV põe o cursor num campo o tempo todo, e o
/// Android abriria o teclado a cada vez, cobrindo metade da tela. Aqui o pedido de abrir que o Flutter
/// manda sozinho é descartado; o campo continua ligado, e o leitor de código de barras e o teclado
/// físico digitam nele normalmente. Quem abre e fecha é o botão (ver KeyboardButton).
class QuietKeyboard {
  /// Há um campo com o cursor.
  final ValueNotifier<bool> hasField = ValueNotifier(false);

  /// A pessoa pediu o teclado. Enquanto estiver aberto, passar de um campo para outro o mantém.
  final ValueNotifier<bool> open = ValueNotifier(false);

  Future<void> toggle() async {
    open.value = !open.value;
    await SystemChannels.textInput.invokeMethod<void>(open.value ? 'TextInput.show' : 'TextInput.hide');
  }

  /// O teclado foi fechado por fora (botão Voltar, tecla de esconder): só volta pelo botão.
  void closed() => open.value = false;

  /// Vê a mensagem do Flutter para o teclado; falso quando ela não deve chegar ao Android.
  bool allows(ByteData? message) {
    if (message == null) return true;
    final call = SystemChannels.textInput.codec.decodeMethodCall(message);
    switch (call.method) {
      case 'TextInput.setClient':
        hasField.value = true;
      case 'TextInput.clearClient':
        hasField.value = false;
      case 'TextInput.show':
        return open.value;
    }
    return true;
  }
}

/// Mensageiro do Flutter com o filtro do teclado; o resto passa direto.
class QuietKeyboardMessenger implements BinaryMessenger {
  QuietKeyboardMessenger(this._inner, this._keyboard);

  final BinaryMessenger _inner;
  final QuietKeyboard _keyboard;

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    if (channel == SystemChannels.textInput.name && !_keyboard.allows(message)) {
      return SynchronousFuture(SystemChannels.textInput.codec.encodeSuccessEnvelope(null));
    }
    return _inner.send(channel, message);
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) => _inner.setMessageHandler(channel, handler);

  @override
  // ignore: deprecated_member_use
  Future<void> handlePlatformMessage(String channel, ByteData? data, PlatformMessageResponseCallback? callback) =>
      // ignore: deprecated_member_use
      _inner.handlePlatformMessage(channel, data, callback);
}

/// Partida do PDV no Android, no lugar de WidgetsFlutterBinding.ensureInitialized().
class QuietKeyboardBinding extends WidgetsFlutterBinding {
  QuietKeyboardBinding(this.quiet);

  final QuietKeyboard quiet;

  @override
  BinaryMessenger createBinaryMessenger() => QuietKeyboardMessenger(super.createBinaryMessenger(), quiet);
}
