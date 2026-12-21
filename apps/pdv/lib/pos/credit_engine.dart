/// Contas do crediário, iguais às do banco (app.credit_schedule, app.credit_position e
/// app.credit_allocate, app.credit_receipt_plan): os dois são conferidos pelos mesmos casos (packages/credit-cases/cases.json).
/// Valores em centavos; percentuais em centésimos (2% = 200); datas como 'AAAA-MM-DD'.
library;

/// Arredonda numerador/denominador (positivos) para o inteiro mais próximo, metade para cima.
int _roundDiv(int numerator, int denominator) => (2 * numerator + denominator) ~/ (2 * denominator);

int _hundredths(Object? value) => ((value as num? ?? 0) * 100).round();
int _cents(Object? value) => ((value as num? ?? 0) * 100).round();

DateTime _day(String text) {
  final parts = text.split('-').map(int.parse).toList();
  return DateTime.utc(parts[0], parts[1], parts[2]);
}

String dayText(DateTime day) =>
    '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

int _daysBetween(String from, String to) => _day(to).difference(_day(from)).inDays;

DateTime _addMonths(DateTime day, int months) {
  final total = day.year * 12 + (day.month - 1) + months;
  return DateTime.utc(total ~/ 12, total % 12 + 1, day.day);
}

/// Forma de vencimento da conta (a própria ou a da filial).
class CreditTerms {
  const CreditTerms({required this.dueMode, required this.closingDay, required this.dueDay, required this.intervalDays});

  factory CreditTerms.fromJson(Map<String, dynamic> json) => CreditTerms(
    dueMode: json['due_mode'] as String? ?? 'closing',
    closingDay: (json['closing_day'] as num?)?.toInt() ?? 25,
    dueDay: (json['due_day'] as num?)?.toInt() ?? 10,
    intervalDays: (json['interval_days'] as num?)?.toInt() ?? 30,
  );

  final String dueMode;
  final int closingDay;
  final int dueDay;
  final int intervalDays;
}

/// Multa e juros da filial da conta.
class CreditPolicy {
  const CreditPolicy({
    required this.lateFeeHundredths,
    required this.monthlyInterestHundredths,
    this.maxInstallments = 3,
    this.blockAfterDays = 30,
    this.amortizationMinHundredths = 5000,
  });

  factory CreditPolicy.fromJson(Map<String, dynamic> json) => CreditPolicy(
    lateFeeHundredths: _hundredths(json['late_fee_percent']),
    monthlyInterestHundredths: _hundredths(json['monthly_interest_percent']),
    maxInstallments: (json['max_installments'] as num?)?.toInt() ?? 3,
    blockAfterDays: (json['block_after_days'] as num?)?.toInt() ?? 30,
    amortizationMinHundredths: _hundredths(json['amortization_min_percent'] ?? 50),
  );

  final int lateFeeHundredths;
  final int monthlyInterestHundredths;
  final int maxInstallments;
  final int blockAfterDays;

  /// Quanto da parcela inteira o pagamento precisa cobrir para o vencimento mudar (50% = 5000).
  final int amortizationMinHundredths;
}

class ScheduledInstallment {
  const ScheduledInstallment({required this.number, required this.dueDate, required this.amountCents});

  final int number;
  final String dueDate;
  final int amountCents;

  Map<String, Object> toJson() => {'number': number, 'due_date': dueDate, 'amount': amountCents / 100};
}

/// Parcelas de uma compra. Centavo que sobra da divisão fica na primeira.
List<ScheduledInstallment> creditSchedule(CreditTerms terms, String soldOn, int amountCents, int count) {
  final sold = _day(soldOn);
  final base = amountCents ~/ count;
  DateTime? firstDue;
  if (terms.dueMode == 'closing') {
    var close = DateTime.utc(sold.year, sold.month, terms.closingDay);
    if (sold.day > terms.closingDay) close = _addMonths(close, 1);
    firstDue = DateTime.utc(close.year, close.month, terms.dueDay);
    if (terms.dueDay <= terms.closingDay) firstDue = _addMonths(firstDue, 1);
  }
  return [
    for (var n = 1; n <= count; n += 1)
      ScheduledInstallment(
        number: n,
        dueDate: dayText(
          terms.dueMode == 'closing' ? _addMonths(firstDue!, n - 1) : sold.add(Duration(days: terms.intervalDays * n)),
        ),
        amountCents: base + (n == 1 ? amountCents - base * count : 0),
      ),
  ];
}

/// Produto de uma parcela: a parte dele e quanto dela ainda está em aberto, sem multa e juros.
typedef InstallmentLine = ({int line, int amountCents, int openCents});

/// Situação de uma parcela em aberto, como a central manda (app.credit_states_by_line).
class InstallmentState {
  const InstallmentState({
    required this.id,
    required this.dueDate,
    required this.amountCents,
    required this.principalOpenCents,
    required this.feeBaseCents,
    required this.feePaidCents,
    required this.interestOpenCents,
    required this.accruedUntil,
    this.feeOpenCents = 0,
    this.lines = const [],
    this.number,
    this.saleId,
    this.pending = false,
  });

  factory InstallmentState.fromJson(Map<String, dynamic> json) => InstallmentState(
    id: '${json['id']}',
    number: (json['number'] as num?)?.toInt(),
    saleId: json['sale_id'] as String?,
    dueDate: json['due_date'] as String,
    amountCents: _cents(json['amount']),
    principalOpenCents: _cents(json['principal_open']),
    feeBaseCents: _cents(json['fee_base']),
    feePaidCents: _cents(json['fee_paid']),
    interestOpenCents: _cents(json['interest_open']),
    accruedUntil: json['accrued_until'] as String? ?? json['due_date'] as String,
    feeOpenCents: _cents(json['fee_open']),
    lines: [
      for (final line in (json['lines'] as List? ?? const []).cast<Map<String, dynamic>>())
        (line: (line['line'] as num).toInt(), amountCents: _cents(line['amount']), openCents: _cents(line['open'])),
    ],
  );

  final String id;
  final int? number;
  final String dueDate;
  final int amountCents;
  final int principalOpenCents;
  final int feeBaseCents;
  final int feePaidCents;
  final int interestOpenCents;
  final String accruedUntil;

  /// Multa que sobrou de um recebimento: é devida qualquer que seja o vencimento. A partir dele
  /// [feeBaseCents] e [feePaidCents] ficam em zero (não há segunda multa sobre a mesma dívida).
  final int feeOpenCents;

  /// Produtos da parcela, na ordem da venda (vazio: a central ainda não mandou).
  final List<InstallmentLine> lines;

  /// Venda que gerou a parcela (a central manda; nas vendas daqui ainda não enviadas, o id da venda).
  final String? saleId;

  /// Parcela de uma venda deste terminal que a central ainda não devolveu: ainda não tem o id da
  /// central, então não dá para marcar no recebimento.
  final bool pending;

  InstallmentState copyWith({int? principalOpenCents, int? feeBaseCents, int? feePaidCents, int? interestOpenCents, String? accruedUntil, int? feeOpenCents, String? dueDate, List<InstallmentLine>? lines}) =>
      InstallmentState(
        id: id,
        number: number,
        saleId: saleId,
        pending: pending,
        dueDate: dueDate ?? this.dueDate,
        amountCents: amountCents,
        principalOpenCents: principalOpenCents ?? this.principalOpenCents,
        feeBaseCents: feeBaseCents ?? this.feeBaseCents,
        feePaidCents: feePaidCents ?? this.feePaidCents,
        interestOpenCents: interestOpenCents ?? this.interestOpenCents,
        accruedUntil: accruedUntil ?? this.accruedUntil,
        feeOpenCents: feeOpenCents ?? this.feeOpenCents,
        lines: lines ?? this.lines,
      );
}

class CreditPosition {
  const CreditPosition({required this.feeCents, required this.interestCents, required this.principalCents});

  final int feeCents;
  final int interestCents;
  final int principalCents;

  int get totalCents => feeCents + interestCents + principalCents;
}

/// Encargos de uma parcela na data: multa uma vez, sobre o que estava em aberto no vencimento; juros
/// simples por dia sobre o valor em aberto, desde o vencimento ou desde a última vez contados.
CreditPosition creditPosition(InstallmentState state, String at, CreditPolicy policy) {
  var fee = state.feeOpenCents;
  var interest = state.interestOpenCents;
  if (_daysBetween(state.dueDate, at) > 0) {
    final total = _roundDiv(state.feeBaseCents * policy.lateFeeHundredths, 10000);
    if (total > state.feePaidCents) fee += total - state.feePaidCents;
    final since = _daysBetween(state.dueDate, state.accruedUntil) > 0 ? state.accruedUntil : state.dueDate;
    final days = _daysBetween(since, at);
    if (days > 0) interest += _roundDiv(state.principalOpenCents * policy.monthlyInterestHundredths * days, 300000);
  }
  return CreditPosition(feeCents: fee, interestCents: interest, principalCents: state.principalOpenCents);
}

class CreditAllocation {
  const CreditAllocation({
    required this.id,
    required this.feeCents,
    required this.interestCents,
    required this.principalCents,
    required this.interestOpenAfterCents,
  });

  final String id;
  final int feeCents;
  final int interestCents;
  final int principalCents;
  final int interestOpenAfterCents;
}

int _byDue(InstallmentState a, InstallmentState b) {
  final due = a.dueDate.compareTo(b.dueDate);
  if (due != 0) return due;
  final number = (a.number ?? 1 << 30).compareTo(b.number ?? 1 << 30);
  return number != 0 ? number : a.id.compareTo(b.id);
}

/// Como um recebimento se divide: multa e juros de cada parcela primeiro (da que vence antes para a
/// que vence depois), depois o valor das parcelas, na mesma ordem. O que sobra volta em excess.
({List<CreditAllocation> allocations, int excessCents}) creditAllocate(
  List<InstallmentState> states,
  int amountCents,
  String at,
  CreditPolicy policy,
) {
  final ordered = [...states]..sort(_byDue);
  var remaining = amountCents;
  final entries = <({String id, int fee, int interest, int interestAfter, int principalOpen})>[];
  for (final state in ordered) {
    final position = creditPosition(state, at, policy);
    final fee = remaining < position.feeCents ? remaining : position.feeCents;
    remaining -= fee;
    final interest = remaining < position.interestCents ? remaining : position.interestCents;
    remaining -= interest;
    entries.add((id: state.id, fee: fee, interest: interest, interestAfter: position.interestCents - interest, principalOpen: position.principalCents));
  }
  final result = <CreditAllocation>[];
  for (final entry in entries) {
    final principal = remaining < entry.principalOpen ? remaining : entry.principalOpen;
    remaining -= principal;
    if (entry.fee + entry.interest + principal > 0) {
      result.add(CreditAllocation(
        id: entry.id,
        feeCents: entry.fee,
        interestCents: entry.interest,
        principalCents: principal,
        interestOpenAfterCents: entry.interestAfter,
      ));
    }
  }
  return (allocations: result, excessCents: remaining);
}

/// Multa e juros da parcela divididos entre os produtos pelo que cada um ainda deve, como na conta do
/// recebimento: a soma dos produtos dá sempre a posição da parcela.
List<({InstallmentLine line, int feeCents, int interestCents})> creditLinePositions(InstallmentState state, CreditPosition position) {
  final lines = [...state.lines]..sort((a, b) => a.line.compareTo(b.line));
  final opens = [for (final line in lines) line.openCents];
  final fees = creditApportion(position.feeCents, opens);
  final interests = creditApportion(position.interestCents, opens);
  return [
    for (var i = 0; i < lines.length; i += 1) (line: lines[i], feeCents: fees[i], interestCents: interests[i]),
  ];
}

/// O valor abatido sem dizer os produtos (recebimento antigo, devolução) se divide pelo que cada um
/// ainda deve (app.credit_split_principal).
List<InstallmentLine> _reduceLines(List<InstallmentLine> lines, int cents) {
  final ordered = [...lines]..sort((a, b) => a.line.compareTo(b.line));
  final cuts = creditApportion(cents, [for (final line in ordered) line.openCents]);
  return [
    for (var i = 0; i < ordered.length; i += 1)
      (line: ordered[i].line, amountCents: ordered[i].amountCents, openCents: ordered[i].openCents - cuts[i]),
  ];
}

/// Aplica um recebimento novo às parcelas, como a central fará (app.sync_apply_credit_receipt).
List<InstallmentState> creditApplyReceipt(List<InstallmentState> states, CreditReceiptPlan plan) {
  final byId = {for (final item in plan.installments) item.id: item};
  return [
    for (final state in states)
      if (byId[state.id] case final item?)
        state.copyWith(
          dueDate: item.newDueDate,
          principalOpenCents: item.principalOpenAfterCents,
          // Multa já calculada: o que sobrou dela fica em aberto e não há outra. Antes do vencimento,
          // só diminui o valor sobre o qual ela seria cobrada.
          feeBaseCents: item.feeOpenAfterCents == null ? state.feeBaseCents - (state.principalOpenCents - item.principalOpenAfterCents) : 0,
          feePaidCents: item.feeOpenAfterCents == null ? null : 0,
          feeOpenCents: item.feeOpenAfterCents,
          interestOpenCents: item.interestOpenAfterCents,
          accruedUntil: item.accruedOn,
          lines: [
            for (final line in state.lines)
              (
                line: line.line,
                amountCents: line.amountCents,
                openCents: line.openCents -
                    (item.discount.lineCents[line.line] ?? 0) -
                    (item.rounding.lineCents[line.line] ?? 0) -
                    (item.payment.lineCents[line.line] ?? 0),
              ),
          ],
        )
      else
        state,
  ].where((state) => state.principalOpenCents > 0).toList();
}

/// Aplica um recebimento às parcelas, como a central fará: o que sobra em aberto depois dele. Com
/// [only], abate só nessas parcelas (as marcadas no recebimento); o resto fica como estava.
List<InstallmentState> creditApplyPayment(
  List<InstallmentState> states,
  int amountCents,
  String at,
  CreditPolicy policy, {
  Set<String>? only,
}) {
  final result = creditAllocate(only == null ? states : [for (final state in states) if (only.contains(state.id)) state], amountCents, at, policy);
  final byId = {for (final allocation in result.allocations) allocation.id: allocation};
  return [
    for (final state in states)
      if (byId[state.id] case final allocation?)
        state.copyWith(
          principalOpenCents: state.principalOpenCents - allocation.principalCents,
          feeBaseCents: _daysBetween(at, state.dueDate) >= 0 ? state.feeBaseCents - allocation.principalCents : null,
          // Multa que já estava calculada (feeBaseCents em zero): o pago baixa o que estava em aberto.
          feePaidCents: state.feeBaseCents == 0 ? null : state.feePaidCents + allocation.feeCents,
          feeOpenCents: state.feeBaseCents == 0 ? state.feeOpenCents - allocation.feeCents : null,
          interestOpenCents: allocation.interestOpenAfterCents,
          accruedUntil: _daysBetween(state.dueDate, at) > 0 ? at : null,
          lines: _reduceLines(state.lines, allocation.principalCents),
        )
      else
        state,
  ].where((state) => state.principalOpenCents > 0).toList();
}

/// Divide [amount] na proporção dos pesos: cada um leva a parte inteira e os centavos que sobram vão um
/// a um para os primeiros com peso, na ordem da lista (app.credit_apportion).
List<int> creditApportion(int amount, List<int> weights) {
  final total = weights.fold(0, (sum, weight) => sum + weight);
  if (total == 0 || amount == 0) return List.filled(weights.length, 0);
  final result = [for (final weight in weights) amount * weight ~/ total];
  var left = amount - result.fold(0, (sum, share) => sum + share);
  for (var i = 0; i < weights.length && left > 0; i += 1) {
    if (weights[i] == 0) continue;
    result[i] += 1;
    left -= 1;
  }
  return result;
}

/// Próxima data do crediário do cliente depois de [after]: o dia de vencimento da fatura ou o
/// intervalo de dias (app.credit_next_due).
String creditNextDue(CreditTerms terms, String after) {
  final day = _day(after);
  if (terms.dueMode == 'days') return dayText(day.add(Duration(days: terms.intervalDays)));
  final due = DateTime.utc(day.year, day.month, terms.dueDay);
  return dayText(due.isAfter(day) ? due : _addMonths(due, 1));
}

/// Produto marcado no recebimento; sem linha, a parcela inteira.
typedef CreditReceiptPick = ({String installmentId, int? line});

/// Uma etapa do recebimento numa parcela: multa, juros e o valor de cada produto (linha > centavos).
class CreditReceiptPart {
  const CreditReceiptPart({required this.feeCents, required this.interestCents, required this.lineCents});

  final int feeCents;
  final int interestCents;
  final Map<int, int> lineCents;

  int get totalCents => feeCents + interestCents + lineCents.values.fold(0, (sum, cents) => sum + cents);
}

class CreditReceiptInstallment {
  const CreditReceiptInstallment({
    required this.id,
    required this.dueDate,
    required this.waiver,
    required this.discount,
    required this.rounding,
    required this.payment,
    required this.feeOpenAfterCents,
    required this.interestOpenAfterCents,
    required this.principalOpenAfterCents,
    required this.accruedOn,
    this.newDueDate,
  });

  final String id;
  final String dueDate;

  /// Vencimento novo; nulo quando não muda.
  final String? newDueDate;
  final CreditReceiptPart waiver;
  final CreditReceiptPart discount;
  final CreditReceiptPart rounding;
  final CreditReceiptPart payment;

  /// Multa que ficou em aberto; nula quando a parcela ainda não teve multa.
  final int? feeOpenAfterCents;
  final int interestOpenAfterCents;
  final int principalOpenAfterCents;
  final String? accruedOn;
}

class CreditReceiptPlan {
  const CreditReceiptPlan({
    required this.totalCents,
    required this.waivedFeeCents,
    required this.waivedInterestCents,
    required this.discountCents,
    required this.roundingCents,
    required this.dueCents,
    required this.appliedCents,
    required this.excessCents,
    required this.installments,
  });

  /// O que os produtos marcados devem na data, com multa e juros.
  final int totalCents;
  final int waivedFeeCents;
  final int waivedInterestCents;
  final int discountCents;
  final int roundingCents;

  /// O que falta pagar depois da retirada, do desconto e do arredondamento.
  final int dueCents;
  final int appliedCents;
  final int excessCents;
  final List<CreditReceiptInstallment> installments;
}

/// A conta do recebimento, igual à da central (app.credit_receipt_plan): parte dos produtos marcados >
/// retirada de multa e juros > desconto (primeiro multa e juros) > arredondamento para baixo > pagamento,
/// com o mesmo percentual na multa, nos juros e no valor. Ordem fixa das divisões: a multa de cada
/// parcela, os juros de cada parcela e o valor de cada produto; parcelas por vencimento, número e id.
CreditReceiptPlan creditReceiptPlan(
  List<InstallmentState> states,
  List<CreditReceiptPick> picks,
  int paidCents,
  String at,
  CreditPolicy policy,
  CreditTerms terms, {
  bool waiveFee = false,
  bool waiveInterest = false,
  int discountCents = 0,
  int roundingCents = 0,
}) {
  final chosen = <InstallmentState>[];
  final positions = <CreditPosition>[];
  final feeParts = <int>[];
  final interestParts = <int>[];
  final otherOpen = <int>[];
  final lineParts = <({int owner, int line, int cents})>[];
  final wholes = {for (final pick in picks) if (pick.line == null) pick.installmentId};
  final marked = {for (final pick in picks) if (pick.line != null) '${pick.installmentId}/${pick.line}'};
  for (final state in [...states]..sort(_byDue)) {
    final lines = [...state.lines]..sort((a, b) => a.line.compareTo(b.line));
    bool isMarked(InstallmentLine line) => line.openCents > 0 && (wholes.contains(state.id) || marked.contains('${state.id}/${line.line}'));
    if (!lines.any(isMarked)) continue;
    final position = creditPosition(state, at, policy);
    final opens = [for (final line in lines) line.openCents];
    final fees = creditApportion(position.feeCents, opens);
    final interests = creditApportion(position.interestCents, opens);
    var fee = 0;
    var interest = 0;
    var other = 0;
    for (var i = 0; i < lines.length; i += 1) {
      if (isMarked(lines[i])) {
        fee += fees[i];
        interest += interests[i];
        lineParts.add((owner: chosen.length, line: lines[i].line, cents: lines[i].openCents));
      } else {
        other += lines[i].openCents;
      }
    }
    chosen.add(state);
    positions.add(position);
    feeParts.add(fee);
    interestParts.add(interest);
    otherOpen.add(other);
  }
  int sum(Iterable<int> values) => values.fold(0, (total, value) => total + value);

  // Partes da conta: as multas (0 a n-1), os juros (n a 2n-1) e os produtos.
  final n = chosen.length;
  final owed = [...feeParts, ...interestParts, for (final part in lineParts) part.cents];
  final total = sum(owed);
  final waived = List.filled(owed.length, 0);
  for (var i = 0; i < 2 * n; i += 1) {
    if (i < n ? !waiveFee : !waiveInterest) continue;
    waived[i] = owed[i];
    owed[i] = 0;
  }
  (List<int>, int) cutDown(int asked) {
    final left = sum(owed);
    final wanted = asked < left ? asked : left;
    final charges = owed.sublist(0, 2 * n);
    final chargeTotal = sum(charges);
    final cut = wanted <= chargeTotal
        ? [...creditApportion(wanted, charges), ...List.filled(lineParts.length, 0)]
        : [...charges, ...creditApportion(wanted - chargeTotal, owed.sublist(2 * n))];
    for (var i = 0; i < owed.length; i += 1) {
      owed[i] -= cut[i];
    }
    return (cut, wanted);
  }

  final (discounted, discountTotal) = cutDown(discountCents);
  final (rounded, roundingTotal) = cutDown(roundingCents);
  final due = sum(owed);
  final applied = paidCents < due ? paidCents : due;
  final paid = creditApportion(applied, owed);

  CreditReceiptPart part(List<int> values, int k) => CreditReceiptPart(
    feeCents: values[k],
    interestCents: values[n + k],
    lineCents: {
      for (var i = 0; i < lineParts.length; i += 1)
        if (lineParts[i].owner == k && values[2 * n + i] > 0) lineParts[i].line: values[2 * n + i],
    },
  );

  final result = <CreditReceiptInstallment>[];
  for (var k = 0; k < n; k += 1) {
    int left(int whole, int i) => whole - waived[i] - discounted[i] - rounded[i] - paid[i];
    var fee = left(positions[k].feeCents, k);
    var interest = left(positions[k].interestCents, n + k);
    var principal = otherOpen[k];
    int? target;
    for (var i = 0; i < lineParts.length; i += 1) {
      if (lineParts[i].owner != k) continue;
      principal += owed[2 * n + i] - paid[2 * n + i];
      if (paid[2 * n + i] > 0) target = 2 * n + i;
    }
    // A parcela nunca fecha o valor com multa ou juros em aberto: um centavo volta para eles.
    if (principal == 0 && fee + interest > 0 && target != null) {
      paid[target] -= 1;
      principal = 1;
      if (fee > 0) {
        paid[k] += 1;
        fee -= 1;
      } else {
        paid[n + k] += 1;
        interest -= 1;
      }
    }
    final state = chosen[k];
    final payment = part(paid, k);
    final cash = payment.totalCents;
    final late = _daysBetween(state.dueDate, at) > 0;
    final reachedDue = _daysBetween(state.dueDate, at) >= 0;
    final enough = cash > 0 && cash * 10000 >= (cash + fee + interest + principal) * policy.amortizationMinHundredths;
    result.add(CreditReceiptInstallment(
      id: state.id,
      dueDate: state.dueDate,
      newDueDate: reachedDue && principal > 0 && enough ? creditNextDue(terms, at) : null,
      waiver: part(waived, k),
      discount: part(discounted, k),
      rounding: part(rounded, k),
      payment: payment,
      feeOpenAfterCents: late || state.feeBaseCents == 0 ? fee : null,
      interestOpenAfterCents: interest,
      principalOpenAfterCents: principal,
      accruedOn: late
          ? (_daysBetween(at, state.accruedUntil) > 0 ? state.accruedUntil : at)
          : state.interestOpenCents > 0
          ? state.accruedUntil
          : null,
    ));
  }
  return CreditReceiptPlan(
    totalCents: total,
    waivedFeeCents: sum(waived.take(n)),
    waivedInterestCents: sum(waived.skip(n)),
    discountCents: discountTotal,
    roundingCents: roundingTotal,
    dueCents: due,
    appliedCents: applied,
    excessCents: paidCents - applied,
    installments: result,
  );
}

/// Score do crediário, de 0 a 1000: pontualidade (até 700) + uso do limite (até 300), como
/// app.credit_score. Pontualidade: parcelas pagas em dia sobre as pagas nos 12 meses (sem nenhuma,
/// metade), caindo 1/60 por dia de atraso da parcela vencida mais antiga. Uso: a parte livre do
/// limite. Arredonda metade para cima (conta exata, sem ponto flutuante).
int creditScore({
  required int paidInstallments,
  required int onTimeInstallments,
  required int overdueDays,
  required int principalOpenCents,
  required int limitCents,
}) {
  final late = BigInt.from(60 - overdueDays.clamp(0, 60));
  // Pontualidade = pn / pd.
  final paid = paidInstallments < 0 ? 0 : paidInstallments;
  final pn = paid == 0 ? BigInt.from(350) * late : BigInt.from(700 * onTimeInstallments.clamp(0, paid)) * late;
  final pd = BigInt.from(paid == 0 ? 60 : paid * 60);
  // Uso = un / ud.
  final limit = limitCents < 0 ? 0 : limitCents;
  final open = principalOpenCents.clamp(0, limit);
  final un = limit == 0 ? BigInt.zero : BigInt.from(300) * BigInt.from(limit - open);
  final ud = BigInt.from(limit == 0 ? 1 : limit);
  final numerator = pn * ud + un * pd;
  final denominator = pd * ud;
  final rounded = ((numerator * BigInt.two + denominator) ~/ (denominator * BigInt.two)).toInt();
  return rounded.clamp(0, 1000);
}

/// Faixa do score para o operador.
String creditScoreBand(int score) => score >= 800
    ? 'Ótimo'
    : score >= 600
    ? 'Bom'
    : score >= 400
    ? 'Regular'
    : 'Ruim';
