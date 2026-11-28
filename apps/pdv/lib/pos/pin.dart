import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Confere o PIN contra o hash que veio da central: pbkdf2-sha256$rodadas$sal$hash (base64).
/// Formato desconhecido nunca confere.
Future<bool> verifyPin(String pin, String hash) async {
  final parts = hash.split(r'$');
  if (parts.length != 4 || parts[0] != 'pbkdf2-sha256') return false;
  final iterations = int.tryParse(parts[1]);
  if (iterations == null || iterations < 100000 || iterations > 5000000) return false;
  final List<int> salt;
  final List<int> expected;
  try {
    salt = base64.decode(parts[2]);
    expected = base64.decode(parts[3]);
  } on FormatException {
    return false;
  }
  final algorithm = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: iterations, bits: expected.length * 8);
  final key = await algorithm.deriveKeyFromPassword(password: pin, nonce: salt);
  final actual = await key.extractBytes();
  if (actual.length != expected.length) return false;
  // Comparação em tempo constante.
  var difference = 0;
  for (var i = 0; i < actual.length; i += 1) {
    difference |= actual[i] ^ expected[i];
  }
  return difference == 0;
}

bool _isSequence(List<int> digits) {
  final steps = [for (var i = 1; i < digits.length; i += 1) digits[i] - digits[i - 1]];
  return steps.every((step) => step == 1) || steps.every((step) => step == -1);
}

/// PIN aceito pela complexidade do perfil (a mesma regra da central):
///   * simple: de 1 a 6 números quaisquer;
///   * medium: de 4 a 6 números, sem todos iguais e sem sequência;
///   * strong: 6 números, sem repetir número e sem sequência (os 3 últimos a central confere).
bool isAcceptablePin(String pin, String complexity) {
  if (complexity == 'simple') return RegExp(r'^\d{1,6}$').hasMatch(pin);
  final digits = pin.split('').map(int.tryParse).toList();
  if (complexity == 'strong') {
    if (!RegExp(r'^\d{6}$').hasMatch(pin)) return false;
    final values = digits.cast<int>();
    return values.toSet().length == values.length && !_isSequence(values);
  }
  if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) return false;
  final values = digits.cast<int>();
  if (values.every((digit) => digit == values.first)) return false;
  return !_isSequence(values);
}

/// Erro do catálogo de cada nível, para a mensagem dizer a regra certa.
String pinRuleError(String complexity) => switch (complexity) {
  'simple' => 'FA641',
  'strong' => 'FA642',
  _ => 'FA965',
};

/// Situação do PIN pelo prazo do perfil: em dia, vencido com tolerância (até 1 dia depois, para quem
/// está sem internet) ou vencido de vez.
enum PinAge { current, expiredGrace, expired }

/// Tolerância depois do vencimento, só para quem não consegue trocar por falta de internet.
const pinGrace = Duration(days: 1);

PinAge pinAge({required DateTime? setAt, required int? maxAgeDays, required DateTime now}) {
  if (setAt == null || maxAgeDays == null || maxAgeDays <= 0) return PinAge.current;
  final due = setAt.add(Duration(days: maxAgeDays));
  if (now.isBefore(due)) return PinAge.current;
  return now.isBefore(due.add(pinGrace)) ? PinAge.expiredGrace : PinAge.expired;
}

/// Data em que o PIN vence (null: não vence).
DateTime? pinDue({required DateTime? setAt, required int? maxAgeDays}) =>
    setAt == null || maxAgeDays == null || maxAgeDays <= 0 ? null : setAt.add(Duration(days: maxAgeDays));
