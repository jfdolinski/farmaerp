import 'dart:io';

import 'channel.dart';
import 'pairing.dart';
import 'state.dart';

/// Lado do tablet: pareia e recebe a venda. Reconectar é com quem usa.
class DisplayClient {
  DisplayClient._(this._channel);

  final SecureChannel _channel;

  static Future<SecureChannel> _open(String host, int port, DisplayKey key) async {
    final socket = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
    try {
      return await SecureChannel.connect(socket, key).timeout(const Duration(seconds: 5));
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  /// Usa o QR Code e devolve a chave definitiva. [store] guarda a chave antes de confirmar ao PDV:
  /// se o tablet falhar aí, o PDV continua com o tablet anterior.
  static Future<DisplayKey> pair(PairingOffer offer, {required String name, required Future<void> Function(DisplayKey key) store, String? host}) async {
    Object? failure;
    for (final address in host == null ? offer.hosts : [host]) {
      SecureChannel? channel;
      try {
        channel = await _open(address, offer.port, DisplayKey(id: offer.keyId, secret: offer.secret));
        await channel.send({'t': 'hello', 'name': name});
        final answer = await channel.receive().timeout(const Duration(seconds: 10));
        if (answer?['t'] != 'paired') throw const ChannelException('pareamento recusado');
        final key = DisplayKey.fromJson(answer!);
        await store(key);
        await channel.send({'t': 'stored'});
        final end = await channel.receive().timeout(const Duration(seconds: 10));
        if (end?['t'] != 'done') throw const ChannelException('pareamento não confirmado');
        return key;
      } catch (error) {
        failure = error;
      } finally {
        channel?.close();
      }
    }
    throw failure ?? const ChannelException('caixa não encontrado');
  }

  static Future<DisplayClient> connect(String host, int port, DisplayKey key, {required String name}) async {
    final channel = await _open(host, port, key);
    await channel.send({'t': 'hello', 'name': name});
    return DisplayClient._(channel);
  }

  Future<void> send(Map<String, Object?> message) => _channel.send(message);

  /// Estados da venda, até a conexão cair. As respostas ao cliente vão para [onReply]; mensagem
  /// desconhecida é ignorada.
  Stream<DisplayState> states({void Function(Map<String, dynamic> message)? onReply}) async* {
    while (true) {
      // O PDV manda um sinal a cada 10 s: sem nada por 30 s, a conexão morreu.
      final message = await _channel.receive().timeout(const Duration(seconds: 30));
      if (message == null) return;
      final state = message['state'];
      if (message['t'] == 'state' && state is Map<String, dynamic>) yield DisplayState.fromJson(state);
      if (const {'balances', 'pinSaved', 'fail'}.contains(message['t'])) onReply?.call(message);
    }
  }

  void close() => _channel.close();
}
