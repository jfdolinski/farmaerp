/// Formatação em português do Brasil, sem depender de pacote de idiomas.
String _thousands(String digits) {
  final buffer = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write('.');
    buffer.write(digits[i]);
  }
  return buffer.toString();
}

/// 1234.5 → "R$ 1.234,50".
String money(num value) {
  final cents = (value.abs() * 100).round();
  final text = 'R\$ ${_thousands((cents ~/ 100).toString())},${(cents % 100).toString().padLeft(2, '0')}';
  return value < 0 && cents > 0 ? '-$text' : text;
}

/// 12 → "12"; 12.5 → "12,5"; 1234.125 → "1.234,125".
String units(num value) {
  final milli = (value.abs() * 1000).round();
  final decimals = (milli % 1000).toString().padLeft(3, '0').replaceFirst(RegExp(r'0+$'), '');
  final text = '${_thousands((milli ~/ 1000).toString())}${decimals.isEmpty ? '' : ',$decimals'}';
  return value < 0 && milli > 0 ? '-$text' : text;
}

/// 87.456 → "87,5%".
String percent(num value) => '${units((value * 10).round() / 10)}%';

const _months = ['janeiro', 'fevereiro', 'março', 'abril', 'maio', 'junho', 'julho', 'agosto', 'setembro', 'outubro', 'novembro', 'dezembro'];

/// Mês de trabalho das telas: ano e mês, com as datas que a central espera.
class Month {
  const Month(this.year, this.month);

  /// O mês de agora em Brasília (UTC-3, sem horário de verão).
  factory Month.current([DateTime? now]) {
    final local = (now ?? DateTime.now()).toUtc().subtract(const Duration(hours: 3));
    return Month(local.year, local.month);
  }

  final int year;
  final int month;

  String _two(int value) => value.toString().padLeft(2, '0');

  /// "2026-12".
  String get key => '$year-${_two(month)}';
  String get firstDay => '$key-01';
  String get lastDay => '$key-${_two(DateTime.utc(year, month + 1, 0).day)}';

  /// "dezembro de 2026".
  String get label => '${_months[month - 1]} de $year';

  Month get previous => month == 1 ? Month(year - 1, 12) : Month(year, month - 1);
  Month get next => month == 12 ? Month(year + 1, 1) : Month(year, month + 1);

  @override
  bool operator ==(Object other) => other is Month && other.year == year && other.month == month;

  @override
  int get hashCode => Object.hash(year, month);
}

/// "2026-12-04T13:05:00Z" → "04/12 10:05" (Brasília).
String dayTime(String iso) {
  final parsed = DateTime.tryParse(iso);
  if (parsed == null) return '';
  final local = parsed.toUtc().subtract(const Duration(hours: 3));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(local.day)}/${two(local.month)} ${two(local.hour)}:${two(local.minute)}';
}

/// [next] é maior que [current] (números separados por ponto)?
bool isNewerVersion(String next, String current) {
  List<int>? parts(String text) => RegExp(r'^\d+(\.\d+)*$').hasMatch(text) ? text.split('.').map(int.parse).toList() : null;
  final a = parts(next);
  final b = parts(current);
  if (a == null || b == null) return false;
  for (var i = 0; i < a.length || i < b.length; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

/// 560 → "560 m"; 1234 → "1,2 km".
String meters(num value) => value < 1000 ? '${value.round()} m' : '${units((value / 100).round() / 10)} km';

/// "2026-12-04T13:05:00Z" → "10:05" (Brasília).
String clock(String iso) {
  final text = dayTime(iso);
  return text.isEmpty ? '' : text.substring(text.length - 5);
}

/// Duração em minutos e segundos: 75 → "1:15".
String minutesSeconds(int seconds) => '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
