import 'dart:convert';

/// Pix por QR Code estático (BR Code do Banco Central): o texto "copia e cola" que o banco do cliente
/// lê. Montado no próprio caixa, sem internet. O sistema não fica sabendo do pagamento: o operador
/// confere o comprovante e lança.
///
/// Fonte: Manual de Padrões para Iniciação do Pix (Banco Central), BR Code no padrão EMV QRCPS-MPM:
/// campos "ID + tamanho (2 dígitos) + valor", arranjo `br.gov.bcb.pix` no campo 26, moeda 986,
/// país BR, nome até 25, cidade até 15, identificador (txid) até 25 letras e números no campo 62 e,
/// no fim, o CRC16-CCITT (polinômio 0x1021, início 0xFFFF) em 4 letras maiúsculas.
class PixCharge {
  const PixCharge({required this.key, required this.receiver, required this.city, required this.cents, this.txid});

  final String key;
  final String receiver;
  final String city;
  final int cents;

  /// Identifica a venda no extrato do banco. Vazio: `***` (sem identificador).
  final String? txid;

  /// O texto "Pix copia e cola", que também vai no QR Code.
  String get code => pixCode(key: key, receiver: receiver, city: city, cents: cents, txid: txid);
}

String _field(String id, String value) {
  final size = utf8.encode(value).length;
  if (size > 99) throw ArgumentError.value(value, id, 'campo do Pix maior que 99');
  return '$id${size.toString().padLeft(2, '0')}$value';
}

/// Só letras simples, sem acento, no tamanho do padrão.
String pixText(String value, int max) {
  const from = 'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ';
  const to = 'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn';
  final buffer = StringBuffer();
  for (final rune in value.runes) {
    final char = String.fromCharCode(rune);
    final index = from.indexOf(char);
    final plain = index >= 0 ? to[index] : char;
    if (plain.codeUnitAt(0) >= 0x20 && plain.codeUnitAt(0) <= 0x7e) buffer.write(plain);
  }
  final text = buffer.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  return text.length > max ? text.substring(0, max).trim() : text;
}

/// Identificador da venda no Pix: só letras e números, até 25.
String pixTxid(String value) {
  final clean = value.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
  return clean.length > 25 ? clean.substring(0, 25) : clean;
}

/// Monta o BR Code. Valor zero ou negativo não entra (o cliente digitaria no banco); aqui sempre vai.
String pixCode({required String key, required String receiver, required String city, required int cents, String? txid}) {
  final id = txid == null || pixTxid(txid).isEmpty ? '***' : pixTxid(txid);
  final buffer = StringBuffer()
    ..write(_field('00', '01'))
    ..write(_field('26', _field('00', 'br.gov.bcb.pix') + _field('01', key)))
    ..write(_field('52', '0000'))
    ..write(_field('53', '986'));
  if (cents > 0) buffer.write(_field('54', '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}'));
  buffer
    ..write(_field('58', 'BR'))
    ..write(_field('59', pixText(receiver, 25)))
    ..write(_field('60', pixText(city, 15)))
    ..write(_field('62', _field('05', id)))
    ..write('6304');
  final text = buffer.toString();
  return '$text${crc16(text)}';
}

/// CRC16-CCITT (0x1021, início 0xFFFF), em hexadecimal maiúsculo com 4 dígitos.
String crc16(String text) {
  var crc = 0xFFFF;
  for (final byte in utf8.encode(text)) {
    crc ^= byte << 8;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) & 0xFFFF : (crc << 1) & 0xFFFF;
    }
  }
  return crc.toRadixString(16).toUpperCase().padLeft(4, '0');
}
