import '../local/local_database.dart';
import 'pos_auth.dart';

/// Formas que o operador conta no fechamento. Convênio não passa pelo caixa.
const countedMethods = {
  'cash': 'Dinheiro',
  'credit_card': 'Cartão de crédito',
  'debit_card': 'Cartão de débito',
  'pix': 'PIX',
};

/// Uma forma do fechamento: o tipo contado e, quando só parte das formas dele entra, quais somar.
typedef ClosingMethod = ({String method, String label, List<String>? only});

/// O que o operador conta no fechamento: um tipo sai quando nenhuma forma ativa dele faz parte (a mesma
/// regra da central). O dinheiro entra sempre; sem o cadastro, valem os quatro tipos.
List<ClosingMethod> closingMethods(List<LocalPaymentForm> forms) => [
  for (final MapEntry(key: method, value: label) in countedMethods.entries)
    if (forms.where((form) => form.kind == method).toList() case final own
        when method == 'cash' || own.isEmpty || own.any((form) => form.inCashClosing))
      (
        method: method,
        label: label,
        only: own.every((form) => form.inCashClosing) ? null : [for (final form in own) if (form.inCashClosing) form.name],
      ),
];

/// Moedas e cédulas da contagem do dinheiro, em centavos.
const coinCents = [1, 5, 10, 25, 50, 100];
const noteCents = [200, 500, 1000, 2000, 5000, 10000, 20000];

/// Soma da contagem (valor em centavos: quantidade).
int breakdownTotal(Map<int, int> breakdown) => breakdown.entries.fold(0, (sum, entry) => sum + entry.key * entry.value);

/// Limite de sangria da pessoa em centavos: vazio é sem teto (administrador); sem perfil com limite, zero.
int? withdrawalLimitCents(LocalUser user) {
  if (user.isAdmin) return null;
  if (!user.limits.containsKey('cash_withdrawal')) return 0;
  final value = user.limits['cash_withdrawal'];
  return value == null ? null : (value * 100).round();
}

/// A sangria cabe no limite do operador? Se não, precisa de quem libere.
bool withdrawalNeedsRelease(LocalUser operator, int amountCents) {
  final limit = withdrawalLimitCents(operator);
  return limit != null && amountCents > limit;
}

/// Quem libera é outra pessoa, com limite de sangria que cubra o valor (o supervisor; acima do limite
/// dele, o gerente).
void checkWithdrawalReleaser({required LocalUser operator, required LocalUser releaser, required int amountCents}) {
  if (releaser.id == operator.id) throw const PosException('FA992');
  final limit = withdrawalLimitCents(releaser);
  if (limit != null && amountCents > limit) throw const PosException('FA992');
}

/// Limite de venda no crediário da pessoa em centavos: vazio é sem teto (administrador); sem perfil
/// com limite, zero.
int? creditSaleLimitCents(LocalUser user) => _limitHundredths(user, 'credit_sale');

/// Tetos do recebimento do crediário: desconto (percentual, em centésimos, e reais, em centavos; vale o
/// menor) e arredondamento (centavos).
int? creditDiscountPercentLimit(LocalUser user) => _limitHundredths(user, 'credit_discount_percent');
int? creditDiscountLimitCents(LocalUser user) => _limitHundredths(user, 'credit_discount_amount');
int? creditRoundingLimitCents(LocalUser user) => _limitHundredths(user, 'credit_rounding');

int? _limitHundredths(LocalUser user, String code) {
  if (user.isAdmin) return null;
  if (!user.limits.containsKey(code)) return 0;
  final value = user.limits[code];
  return value == null ? null : (value * 100).round();
}
