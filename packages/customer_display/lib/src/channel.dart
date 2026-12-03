import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'pairing.dart';

class ChannelException implements Exception {
  const ChannelException(this.reason);

  final String reason;

  @override
  String toString() => 'ChannelException: $reason';
}

const _maxFrame = 512 * 1024;
const _maxHello = 1024;

final _x25519 = X25519();
final _aead = Chacha20.poly1305Aead();

/// Canal cifrado sobre um socket comum. Cada conexão tem chaves novas (X25519), misturadas ao segredo
/// do pareamento: sem o segredo, ninguém lê, altera ou se passa por um dos lados. As mensagens são
/// numeradas, então repetir ou trocar a ordem também derruba a conexão.
class SecureChannel {
  SecureChannel._(this._socket, this._frames, this._sendKey, this._receiveKey);

  final Socket _socket;
  final _FrameReader _frames;
  final SecretKey _sendKey;
  final SecretKey _receiveKey;
  var _sent = 0;
  var _received = 0;
  Future<void> _sending = Future.value();

  /// Lado do tablet.
  static Future<SecureChannel> connect(Socket socket, DisplayKey key) async {
    final frames = _FrameReader(socket);
    final pair = await _x25519.newKeyPair();
    final public = await pair.extractPublicKey();
    final hello = utf8.encode(jsonEncode({'v': displayProtocol, 'k': key.id, 'e': base64UrlEncode(public.bytes)}));
    _write(socket, hello);
    await socket.flush();
    final answer = await frames.next(_maxHello);
    final keys = await _derive(pair, _publicKey(answer), key.secret, hello, answer);
    return SecureChannel._(socket, frames, keys.$1, keys.$2);
  }

  /// Lado do PDV. [secretOf] devolve o segredo do id apresentado, ou null quando não é conhecido.
  static Future<(SecureChannel, String)> accept(Socket socket, String? Function(String keyId) secretOf) async {
    final frames = _FrameReader(socket);
    final hello = await frames.next(_maxHello);
    final String keyId;
    try {
      final data = jsonDecode(utf8.decode(hello)) as Map<String, dynamic>;
      if (data['v'] != displayProtocol) throw const ChannelException('versão');
      keyId = data['k'] as String;
    } on ChannelException {
      rethrow;
    } catch (_) {
      throw const ChannelException('apresentação inválida');
    }
    final secret = secretOf(keyId);
    if (secret == null) throw const ChannelException('tablet desconhecido');
    final pair = await _x25519.newKeyPair();
    final public = await pair.extractPublicKey();
    final answer = utf8.encode(jsonEncode({'v': displayProtocol, 'e': base64UrlEncode(public.bytes)}));
    final keys = await _derive(pair, _publicKey(hello), secret, hello, answer);
    _write(socket, answer);
    await socket.flush();
    return (SecureChannel._(socket, frames, keys.$2, keys.$1), keyId);
  }

  /// Próxima mensagem, ou null quando o outro lado encerrou.
  Future<Map<String, dynamic>?> receive() async {
    final frame = await _frames.nextOrNull(_maxFrame);
    if (frame == null) return null;
    try {
      final clear = await _aead.decrypt(
        SecretBox.fromConcatenation(
          [..._nonce(_received), ...frame],
          nonceLength: 12,
          macLength: 16,
        ),
        secretKey: _receiveKey,
      );
      _received++;
      return jsonDecode(utf8.decode(clear)) as Map<String, dynamic>;
    } catch (_) {
      throw const ChannelException('mensagem não confere');
    }
  }


  Future<void> send(Map<String, Object?> message) {
    final done = _sending.then((_) async {
      final clear = utf8.encode(jsonEncode(message));
      if (clear.length > _maxFrame - 64) throw const ChannelException('mensagem grande demais');
      final box = await _aead.encrypt(clear, secretKey: _sendKey, nonce: _nonce(_sent));
      _sent++;
      _write(_socket, [...box.cipherText, ...box.mac.bytes]);
      await _socket.flush();
    });
    _sending = done.then((_) {}, onError: (_) {});
    return done;
  }

  void close() {
    _frames.cancel();
    _socket.destroy();
  }

  static SimplePublicKey _publicKey(List<int> message) {
    try {
      final data = jsonDecode(utf8.decode(message)) as Map<String, dynamic>;
      final bytes = base64Url.decode(data['e'] as String);
      if (bytes.length != 32) throw const FormatException();
      return SimplePublicKey(bytes, type: KeyPairType.x25519);
    } catch (_) {
      throw const ChannelException('apresentação inválida');
    }
  }

  /// Chaves dos dois sentidos: (tablet para PDV, PDV para tablet).
  static Future<(SecretKey, SecretKey)> _derive(
    SimpleKeyPair own,
    SimplePublicKey other,
    String secret,
    List<int> hello,
    List<int> answer,
  ) async {
    final shared = await _x25519.sharedSecretKey(keyPair: own, remotePublicKey: other);
    final transcript = await Sha256().hash([...hello, ...answer]);
    Future<SecretKey> key(String direction) async => Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey([...await shared.extractBytes(), ...decodeToken(secret)]),
      nonce: decodeToken(secret),
      info: [...utf8.encode('suri-tela/$displayProtocol/$direction'), ...transcript.bytes],
    );
    return (await key('tablet'), await key('pdv'));
  }

  static List<int> _nonce(int counter) => Uint8List(12)..buffer.asByteData().setUint64(4, counter);

  static void _write(Socket socket, List<int> payload) {
    // Num envio só: tamanho e conteúdo juntos.
    final frame = Uint8List(4 + payload.length)..setAll(4, payload);
    frame.buffer.asByteData().setUint32(0, payload.length);
    socket.add(frame);
  }
}

/// Separa o fluxo em quadros (4 bytes com o tamanho e o conteúdo).
class _FrameReader {
  _FrameReader(Stream<Uint8List> source) {
    _subscription = source.listen(
      (chunk) {
        _buffer.addAll(chunk);
        // Quem manda sem parar não enche a memória: pausa até alguém ler.
        if (_buffer.length > _maxFrame) _subscription.pause();
        _wake();
      },
      onError: (Object _) => _end(),
      onDone: _end,
    );
  }

  late final StreamSubscription<Uint8List> _subscription;
  final _buffer = <int>[];
  var _ended = false;
  Completer<void>? _waiting;

  void _wake() {
    _waiting?.complete();
    _waiting = null;
  }

  void _end() {
    _ended = true;
    _wake();
  }

  void cancel() {
    unawaited(_subscription.cancel());
    _end();
  }

  Future<Uint8List> next(int max) async => await nextOrNull(max) ?? (throw const ChannelException('conexão encerrada'));

  Future<Uint8List?> nextOrNull(int max) async {
    while (true) {
      if (_buffer.length >= 4) {
        final length = ByteData.sublistView(Uint8List.fromList(_buffer.sublist(0, 4))).getUint32(0);
        if (length > max) throw const ChannelException('quadro grande demais');
        if (_buffer.length >= 4 + length) {
          final frame = Uint8List.fromList(_buffer.sublist(4, 4 + length));
          _buffer.removeRange(0, 4 + length);
          if (_subscription.isPaused) _subscription.resume();
          return frame;
        }
        if (_subscription.isPaused) _subscription.resume();
      }
      if (_ended) return null;
      await (_waiting ??= Completer<void>()).future;
    }
  }
}
