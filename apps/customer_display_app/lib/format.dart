String money(int cents) {
  final whole = (cents.abs() ~/ 100).toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => '.');
  return '${cents < 0 ? '-' : ''}R\$ $whole,${(cents.abs() % 100).toString().padLeft(2, '0')}';
}

String date(String iso) {
  final parts = iso.split('-');
  return parts.length == 3 ? '${parts[2]}/${parts[1]}/${parts[0]}' : iso;
}

/// CPF (até 11 números) ou CNPJ (12 a 14) com a máscara, enquanto o cliente digita.
String documentMask(String digits) {
  if (digits.length <= 11) return cpfMask(digits);
  final text = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i == 2 || i == 5) text.write('.');
    if (i == 8) text.write('/');
    if (i == 12) text.write('-');
    text.write(digits[i]);
  }
  return text.toString();
}

String cpfMask(String digits) {
  final text = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i == 3 || i == 6) text.write('.');
    if (i == 9) text.write('-');
    text.write(digits[i]);
  }
  return text.toString();
}

String quantity(int milli, {bool byWeight = false}) {
  if (byWeight) return '${milli ~/ 1000},${(milli % 1000).toString().padLeft(3, '0')} kg';
  if (milli % 1000 == 0) return '${milli ~/ 1000}';
  final fraction = (milli % 1000).toString().padLeft(3, '0').replaceFirst(RegExp(r'0+$'), '');
  return '${milli ~/ 1000},$fraction';
}
