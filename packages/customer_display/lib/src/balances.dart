int _cents(Object? value) => value is num ? (value * 100).round() : 0;

class DisplayInstallment {
  const DisplayInstallment({required this.dueDate, required this.cents, required this.overdue});

  /// AAAA-MM-DD.
  final String dueDate;
  final int cents;
  final bool overdue;
}

/// Saldos que o cliente vê depois do PIN. Só passam pela memória: nada é gravado no tablet.
class DisplayBalances {
  const DisplayBalances({this.cashbackCents, this.cashbackWaitingCents = 0, this.limitCents, this.availableCents = 0, this.installments = const []});

  factory DisplayBalances.fromJson(Map<String, dynamic> json) {
    final cashback = json['cashback'];
    final credit = json['credit'];
    final list = credit is Map ? credit['installments'] : null;
    return DisplayBalances(
      cashbackCents: cashback is Map ? _cents(cashback['available']) : null,
      cashbackWaitingCents: cashback is Map ? _cents(cashback['waiting']) : 0,
      limitCents: credit is Map ? _cents(credit['limit']) : null,
      availableCents: credit is Map ? _cents(credit['available']) : 0,
      installments: [
        if (list is List)
          for (final item in list.whereType<Map>())
            DisplayInstallment(dueDate: '${item['dueDate']}', cents: _cents(item['amount']), overdue: item['overdue'] == true),
      ],
    );
  }

  /// null: sem cashback autorizado.
  final int? cashbackCents;
  final int cashbackWaitingCents;

  /// null: sem crediário.
  final int? limitCents;
  final int availableCents;
  final List<DisplayInstallment> installments;
}

/// CNPJ só de números com os dígitos certos (o teclado do tablet não tem letras).
bool isCnpj(String digits) {
  if (!RegExp(r'^\d{14}$').hasMatch(digits) || RegExp(r'^(\d)\1{13}$').hasMatch(digits)) return false;
  int digit(String base) {
    final weights = base.length == 12 ? const [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : const [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    var total = 0;
    for (var i = 0; i < base.length; i++) {
      total += int.parse(base[i]) * weights[i];
    }
    final rest = total % 11;
    return rest < 2 ? 0 : 11 - rest;
  }

  final first = digit(digits.substring(0, 12));
  return digits.endsWith('$first${digit('${digits.substring(0, 12)}$first')}');
}

/// CPF com os dígitos certos, para o tablet avisar na hora.
bool isCpf(String digits) {
  if (!RegExp(r'^\d{11}$').hasMatch(digits) || RegExp(r'^(\d)\1{10}$').hasMatch(digits)) return false;
  for (final size in [9, 10]) {
    var sum = 0;
    for (var i = 0; i < size; i++) {
      sum += int.parse(digits[i]) * (size + 1 - i);
    }
    final rest = sum * 10 % 11;
    if ((rest == 10 ? 0 : rest) != int.parse(digits[size])) return false;
  }
  return true;
}
