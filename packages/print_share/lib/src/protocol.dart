import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Versão da conversa. Só muda quando o outro lado deixaria de entender; campo novo não muda a
/// versão (quem não conhece ignora).
const printShareProtocol = 1;

/// Porta padrão do Suri Impressão na rede da loja.
const printSharePort = 47640;

/// Maior trabalho aceito (PDF da DANFE com folga).
const maxJobBytes = 20 * 1024 * 1024;

/// Diferença de relógio aceita entre o PDV e o Suri Impressão.
const maxClockSkew = Duration(minutes: 5);

/// Tipo da impressora compartilhada: a térmica recebe os comandos da bobina (ESC/POS) e a A4, PDF.
enum PrinterKind {
  thermal('Térmica (cupom)'),
  a4('A4 (DANFE e relatórios)');

  const PrinterKind(this.label);

  final String label;

  static PrinterKind parse(String? value) => PrinterKind.values.firstWhere(
    (kind) => kind.name == value,
    orElse: () => throw const FormatException('tipo de impressora'),
  );
}

/// O que vai para a impressora: comandos da bobina ou PDF.
enum JobType {
  escpos,
  pdf;

  static JobType parse(String? value) => JobType.values.firstWhere(
    (type) => type.name == value,
    orElse: () => throw const FormatException('tipo de trabalho'),
  );

  /// Cada tipo de trabalho vai só para o tipo de impressora certo.
  PrinterKind get printerKind => this == JobType.escpos ? PrinterKind.thermal : PrinterKind.a4;
}

/// Impressora que o Suri Impressão oferece na rede.
class SharedPrinter {
  const SharedPrinter({required this.id, required this.name, required this.kind});

  factory SharedPrinter.fromJson(Map<String, dynamic> json) => SharedPrinter(
    id: json['id'] as String,
    name: json['name'] as String,
    kind: PrinterKind.parse(json['kind'] as String?),
  );

  /// Identificador estável (não muda se o nome mudar).
  final String id;

  /// Nome que aparece no PDV.
  final String name;
  final PrinterKind kind;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'kind': kind.name};
}

/// Chave do PDV pareado, guardada pelos dois lados. O segredo nunca passa aberto pela rede.
class PrintKey {
  const PrintKey({required this.id, required this.secret});

  factory PrintKey.fromJson(Map<String, dynamic> json) => PrintKey(id: json['id'] as String, secret: json['secret'] as String);

  final String id;
  final String secret;

  Map<String, Object?> toJson() => {'id': id, 'secret': secret};
}

Uint8List randomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

String randomToken(int length) => base64UrlEncode(randomBytes(length)).replaceAll('=', '');

Uint8List decodeToken(String token) => base64Url.decode(base64Url.normalize(token));

/// Código de pareamento: 6 dígitos.
String newPairingCode() {
  final random = Random.secure();
  return List.generate(6, (_) => random.nextInt(10)).join();
}

final _hmac = Hmac.sha256();

Future<String> sha256Hex(List<int> bytes) async {
  final hash = await Sha256().hash(bytes);
  return [for (final byte in hash.bytes) byte.toRadixString(16).padLeft(2, '0')].join();
}

/// Assinatura de um pedido: método, caminho com a consulta, hora (ms) e o resumo do corpo.
Future<String> signRequest(String secret, String method, String target, int timeMs, String bodyHash) async {
  final mac = await _hmac.calculateMac(
    utf8.encode('$method\n$target\n$timeMs\n$bodyHash'),
    secretKey: SecretKey(decodeToken(secret)),
  );
  return base64UrlEncode(mac.bytes).replaceAll('=', '');
}

/// Prova de que o servidor tem o segredo deste PDV. O texto começa diferente de um pedido assinado, para
/// uma prova nunca servir como pedido, e leva o endereço chamado: outro computador não consegue
/// repassar a pergunta ao verdadeiro e usar a resposta como sua.
Future<String> serverProof(String secret, String keyId, String nonce, String host) async {
  final mac = await _hmac.calculateMac(
    utf8.encode('suri-impressao/servidor|$keyId|$nonce|$host'),
    secretKey: SecretKey(decodeToken(secret)),
  );
  return base64UrlEncode(mac.bytes).replaceAll('=', '');
}

/// Compara sem vazar pelo tempo onde a diferença está.
bool sameText(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i += 1) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

// ---- Pareamento ----
//
// Os dois lados trocam chaves de uso único (X25519) e misturam o resultado. Quem só escuta a rede
// não descobre o segredo do PDV. O PDV prova que sabe o código mostrado no Suri Impressão, e o
// segredo volta cifrado com a chave da troca.

final _x25519 = X25519();
final _aead = Chacha20.poly1305Aead();

/// Chave da troca: X25519, passada pelo HKDF com as duas chaves públicas e o número da sessão.
Future<SecretKey> pairingKey(SimpleKeyPair own, List<int> otherPublic, List<int> clientPublic, List<int> serverPublic, String sessionId) async {
  final shared = await _x25519.sharedSecretKey(
    keyPair: own,
    remotePublicKey: SimplePublicKey(otherPublic, type: KeyPairType.x25519),
  );
  return Hkdf(hmac: _hmac, outputLength: 32).deriveKey(
    secretKey: shared,
    nonce: [...clientPublic, ...serverPublic],
    info: utf8.encode('suri-impressao/pareamento/$sessionId'),
  );
}

Future<SimpleKeyPair> newPairingKeyPair() => _x25519.newKeyPair();

/// Prova de que o PDV sabe o código, ligada a esta troca de chaves.
Future<String> pairingProof(SecretKey key, String code, String sessionId) async {
  final mac = await _hmac.calculateMac(utf8.encode('codigo|$sessionId|$code'), secretKey: key);
  return base64UrlEncode(mac.bytes).replaceAll('=', '');
}

/// Segredo cifrado para a volta do pareamento: nonce, texto cifrado e verificação, juntos.
Future<String> sealSecret(SecretKey key, String secret) async {
  final box = await _aead.encrypt(decodeToken(secret), secretKey: key);
  return base64UrlEncode(box.concatenation()).replaceAll('=', '');
}

Future<String> openSecret(SecretKey key, String sealed) async {
  final box = SecretBox.fromConcatenation(
    decodeToken(sealed),
    nonceLength: _aead.nonceLength,
    macLength: _aead.macAlgorithm.macLength,
  );
  return base64UrlEncode(await _aead.decrypt(box, secretKey: key)).replaceAll('=', '');
}
