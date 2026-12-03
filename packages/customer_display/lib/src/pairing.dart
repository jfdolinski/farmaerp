import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Versão da conversa. Só muda quando o outro lado deixaria de entender; campo ou mensagem nova não
/// muda a versão (quem não conhece ignora).
const displayProtocol = 1;

/// Porta padrão do PDV na rede da loja.
const displayPort = 47630;

const _prefix = 'suri-tela:';

Uint8List randomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

String randomToken(int length) => base64UrlEncode(randomBytes(length)).replaceAll('=', '');

Uint8List decodeToken(String token) => base64Url.decode(base64Url.normalize(token));

/// O que o QR Code do PDV leva ao tablet: onde está o caixa e o segredo de uso único.
class PairingOffer {
  const PairingOffer({required this.cashierId, required this.hosts, required this.port, required this.keyId, required this.secret});

  factory PairingOffer.parse(String text) {
    try {
      if (!text.startsWith(_prefix)) throw const FormatException();
      final data = jsonDecode(utf8.decode(decodeToken(text.substring(_prefix.length)))) as Map<String, dynamic>;
      if (data['v'] != displayProtocol) throw const FormatException();
      final secret = data['s'] as String;
      if (decodeToken(secret).length != 32) throw const FormatException();
      return PairingOffer(
        cashierId: data['c'] as String,
        hosts: (data['h'] as List).cast<String>(),
        port: data['p'] as int,
        keyId: data['k'] as String,
        secret: secret,
      );
    } catch (_) {
      throw const FormatException('QR Code não é o da tela do cliente');
    }
  }

  final String cashierId;
  final List<String> hosts;
  final int port;
  final String keyId;
  final String secret;

  String encode() => _prefix + base64UrlEncode(utf8.encode(jsonEncode({
    'v': displayProtocol, 'c': cashierId, 'h': hosts, 'p': port, 'k': keyId, 's': secret,
  }))).replaceAll('=', '');
}

/// Ligação guardada pelos dois lados depois do pareamento.
class DisplayKey {
  const DisplayKey({required this.id, required this.secret});

  factory DisplayKey.fromJson(Map<String, dynamic> json) => DisplayKey(id: json['id'] as String, secret: json['secret'] as String);

  final String id;
  final String secret;

  Map<String, Object?> toJson() => {'id': id, 'secret': secret};
}
