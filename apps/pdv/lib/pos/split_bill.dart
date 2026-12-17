import 'cart.dart';

/// Conta dividida em partes iguais: de 2 a 20 pessoas.
const splitMinPeople = 2;
const splitMaxPeople = 20;

/// Parte de quem paga primeiro entre [people] pessoas: os centavos que sobram vão nela.
int splitFirstShare(int poolCents, int people) => poolCents <= 0 ? 0 : poolCents ~/ people + poolCents % people;

/// As partes de [totalCents] entre [people] pessoas: iguais, com os centavos que sobram na primeira.
List<int> splitShares(int totalCents, int people) => [
  for (var person = 1; person <= people; person += 1)
    person == 1 ? splitFirstShare(totalCents, people) : (totalCents <= 0 ? 0 : totalCents ~/ people),
];

/// A vez na conta dividida: quem paga agora ([person] de [of]), a parte dessa pessoa ([dueCents],
/// calculada sobre o saldo) e quanto ela já lançou ([paidCents]).
class SplitTurn {
  const SplitTurn({required this.person, required this.of, required this.dueCents, required this.paidCents, required this.last});

  final int person;
  final int of;
  final int dueCents;
  final int paidCents;

  /// Só falta esta pessoa: ela paga o que sobrar (e o troco dela é o troco da venda).
  final bool last;

  /// Quanto falta desta pessoa.
  int get leftCents => dueCents - paidCents > 0 ? dueCents - paidCents : 0;
}

/// Quem paga agora na conta dividida de [cart] (null: sem divisão ou todas as partes pagas).
///
/// A pessoa que completou a parte dela fica paga ([Payment.splitClosed]), mesmo que o total mude
/// depois. A vez é da primeira que ainda não pagou; a parte dela é o saldo (o que falta mais o que
/// ela já lançou) dividido pelas pessoas que faltam, com os centavos que sobram nela. Assim, se o
/// total muda (desconto, item), as partes que faltam se refazem sobre o saldo.
/// [totalCents]: o total a considerar (por exemplo, já com o desconto da forma escolhida).
SplitTurn? splitTurnOf(Cart cart, {int? totalCents}) {
  final people = cart.splitCount;
  if (people == null) return null;
  final closed = {for (final payment in cart.payments) if (payment.splitClosed && payment.splitPart != null) payment.splitPart!};
  int? person;
  for (var candidate = 1; candidate <= people; candidate += 1) {
    if (!closed.contains(candidate)) {
      person = candidate;
      break;
    }
  }
  final total = totalCents ?? cart.totalCents;
  final remaining = total - cart.paidCents > 0 ? total - cart.paidCents : 0;
  // Todas pagas, mas o total subiu depois (item a mais): a diferença fica com a última pessoa.
  if (person == null) {
    if (remaining == 0) return null;
    final paid = cart.payments.where((payment) => payment.splitPart == people).fold(0, (sum, payment) => sum + payment.amountCents);
    return SplitTurn(person: people, of: people, dueCents: remaining + paid, paidCents: paid, last: true);
  }
  final paid = cart.payments.where((payment) => payment.splitPart == person).fold(0, (sum, payment) => sum + payment.amountCents);
  final left = people - closed.length;
  final pool = remaining + paid;
  return SplitTurn(
    person: person,
    of: people,
    dueCents: left <= 1 ? pool : splitFirstShare(pool, left),
    paidCents: paid,
    last: left <= 1,
  );
}
