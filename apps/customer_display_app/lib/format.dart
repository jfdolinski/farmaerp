String money(int cents) {
  final whole = (cents.abs() ~/ 100).toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => '.');
  return '${cents < 0 ? '-' : ''}R\$ $whole,${(cents.abs() % 100).toString().padLeft(2, '0')}';
}

String quantity(int milli) {
  if (milli % 1000 == 0) return '${milli ~/ 1000}';
  final fraction = (milli % 1000).toString().padLeft(3, '0').replaceFirst(RegExp(r'0+$'), '');
  return '${milli ~/ 1000},$fraction';
}
