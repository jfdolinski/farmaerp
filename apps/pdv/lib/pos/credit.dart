import 'credit_engine.dart';

/// Dia em São Paulo (UTC-3, sem horário de verão desde 2019), como a central conta os vencimentos.
String saoPauloDay(DateTime instant) => dayText(instant.toUtc().subtract(const Duration(hours: 3)));

/// Uma forma de um recebimento do crediário (método da central: cash, credit_card, debit_card, pix).
typedef CreditReceiptPayment = ({String method, int amountCents, String? cardBrand, String? authorizationCode});

/// O que o operador abateu num recebimento: multa e juros retirados, desconto e arredondamento.
class CreditAbatement {
  const CreditAbatement({this.waiveFee = false, this.waiveInterest = false, this.discountCents = 0, this.roundingCents = 0});

  final bool waiveFee;
  final bool waiveInterest;
  final int discountCents;
  final int roundingCents;
}

/// Abatimento que pode precisar de supervisor (a chave de `releases` no envio).
enum CreditAbatementKind {
  waiver('Retirar multa e juros'),
  discount('Desconto'),
  rounding('Arredondamento');

  const CreditAbatementKind(this.label);

  final String label;
}

/// Liberação de um abatimento: quem liberou e até quanto. Valor ou percentual maior pede outra.
typedef CreditAbatementRelease = ({String supervisorId, String supervisorName, int cents, int percentHundredths});

/// Dependente que pode comprar no crediário do titular.
class CreditDependent {
  const CreditDependent({required this.id, required this.name, required this.relationship});

  final String id;
  final String name;
  final String relationship;
}

/// Produto de uma venda no crediário (o total é o do item na venda inteira).
class CreditSaleItem {
  const CreditSaleItem({required this.line, required this.name, required this.quantityMilli, required this.totalCents});

  /// Linha do item na venda: é a chave do produto na parcela.
  final int line;
  final String name;
  final int quantityMilli;
  final int totalCents;
}

/// Venda com parcela em aberto, como a central mandou: para mostrar cada parcela por produto.
class CreditSale {
  const CreditSale({
    required this.id,
    required this.code,
    required this.soldAt,
    required this.branchName,
    required this.installmentCount,
    required this.items,
  });

  static CreditSale fromJson(Map<String, dynamic> json) => CreditSale(
    id: '${json['sale_id']}',
    code: '${json['code'] ?? ''}',
    soldAt: DateTime.tryParse('${json['sold_at']}'),
    branchName: '${json['branch_name'] ?? ''}',
    installmentCount: (json['installment_count'] as num?)?.toInt() ?? 0,
    items: [
      for (final (index, item) in (json['items'] as List? ?? const []).cast<Map<String, dynamic>>().indexed)
        CreditSaleItem(
          line: (item['line'] as num?)?.toInt() ?? index + 1,
          name: '${item['name']}',
          quantityMilli: (((item['quantity'] as num?) ?? 0) * 1000).round(),
          totalCents: (((item['total'] as num?) ?? 0) * 100).round(),
        ),
    ],
  );

  final String id;
  final String code;
  final DateTime? soldAt;
  final String branchName;
  final int installmentCount;
  final List<CreditSaleItem> items;

  /// Quanto de [installmentCents] cabe a cada produto, pelo peso do produto na venda. O que sobra
  /// do arredondamento fica no último, e a soma dá sempre a parcela.
  List<int> splitCents(int installmentCents) {
    final total = items.fold(0, (sum, item) => sum + item.totalCents);
    if (items.isEmpty) return const [];
    if (total <= 0) return [for (var i = 0; i < items.length; i += 1) i == items.length - 1 ? installmentCents : 0];
    final shares = [for (final item in items) item.totalCents * installmentCents ~/ total];
    shares[shares.length - 1] += installmentCents - shares.fold(0, (sum, cents) => sum + cents);
    return shares;
  }
}

/// Números do cliente calculados na central (últimos 12 meses).
class CreditStats {
  const CreditStats({
    this.avgPaymentDays,
    this.paidInstallments = 0,
    this.onTimeInstallments = 0,
    this.avgTicketCents, this.salesCount = 0, this.groupName});

  static CreditStats fromJson(Object? value) {
    if (value is! Map) return const CreditStats();
    final json = value.cast<String, dynamic>();
    final ticket = json['avg_ticket'] as num?;
    return CreditStats(
      avgPaymentDays: (json['avg_payment_days'] as num?)?.toDouble(),
      paidInstallments: (json['paid_installments'] as num?)?.toInt() ?? 0,
      onTimeInstallments: (json['on_time_installments'] as num?)?.toInt() ?? 0,
      avgTicketCents: ticket == null ? null : (ticket * 100).round(),
      salesCount: (json['sales_count'] as num?)?.toInt() ?? 0,
      groupName: json['customer_group_name'] as String?,
    );
  }

  /// Média de dias entre o vencimento e o pagamento (negativo: pagou antes). Nulo sem histórico.
  final double? avgPaymentDays;
  final int paidInstallments;

  /// Das pagas, quantas até o vencimento (para o score).
  final int onTimeInstallments;
  final int? avgTicketCents;
  final int salesCount;
  final String? groupName;
}

/// Situação do crediário numa data: o que está em aberto, os encargos, o disponível e o atraso.
class CreditSummary {
  const CreditSummary({
    required this.principalOpenCents,
    required this.chargesOpenCents,
    required this.availableCents,
    required this.overdueDays,
    required this.blockedByOverdue,
    required this.positions,
  });

  final int principalOpenCents;
  final int chargesOpenCents;
  final int availableCents;
  final int overdueDays;
  final bool blockedByOverdue;

  /// Cada parcela em aberto, com a multa e os juros da data.
  final List<({InstallmentState state, CreditPosition position})> positions;

  int get totalOpenCents => principalOpenCents + chargesOpenCents;
}

/// Crediário do cliente como a central mandou (pdv_customer_data.credit).
class CreditAccount {
  const CreditAccount({
    required this.accountId,
    required this.blocked,
    required this.limitCents,
    required this.terms,
    required this.policy,
    required this.installments,
    required this.dependents,
    this.sales = const {},
    this.stats = const CreditStats(),
  });

  static CreditAccount? fromJson(Object? value) {
    if (value is! Map) return null;
    final json = value.cast<String, dynamic>();
    final sales = {
      for (final item in (json['sales'] as List? ?? const []).cast<Map<String, dynamic>>())
        '${item['sale_id']}': CreditSale.fromJson(item),
    };
    return CreditAccount(
      accountId: '${json['account_id']}',
      blocked: json['status'] == 'blocked',
      limitCents: (((json['credit_limit'] as num?) ?? 0) * 100).round(),
      terms: CreditTerms.fromJson((json['terms'] as Map? ?? const {}).cast<String, dynamic>()),
      policy: CreditPolicy.fromJson((json['policy'] as Map? ?? const {}).cast<String, dynamic>()),
      installments: [
        for (final item in (json['installments'] as List? ?? const []).cast<Map<String, dynamic>>())
          _withLines(InstallmentState.fromJson(item), sales),
      ],
      dependents: [
        for (final item in (json['dependents'] as List? ?? const []).cast<Map<String, dynamic>>())
          CreditDependent(id: '${item['id']}', name: '${item['name']}', relationship: '${item['relationship']}'),
      ],
      sales: sales,
      stats: CreditStats.fromJson(json['stats']),
    );
  }

  /// Parcela que desceu antes de a central mandar os produtos: monta pela venda, com o que está em
  /// aberto dividido pelo peso de cada um (sem a venda, uma linha só, a 1).
  static InstallmentState _withLines(InstallmentState state, Map<String, CreditSale> sales) {
    if (state.lines.isNotEmpty) return state;
    final sale = sales[state.saleId];
    if (sale == null || sale.items.isEmpty) {
      return state.copyWith(lines: [(line: 1, amountCents: state.amountCents, openCents: state.principalOpenCents)]);
    }
    final amounts = sale.splitCents(state.amountCents);
    final opens = creditApportion(state.principalOpenCents, amounts);
    return state.copyWith(lines: [
      for (var i = 0; i < sale.items.length; i += 1) (line: sale.items[i].line, amountCents: amounts[i], openCents: opens[i]),
    ]);
  }

  final String accountId;
  final bool blocked;
  final int limitCents;
  final CreditTerms terms;
  final CreditPolicy policy;
  final List<InstallmentState> installments;
  final List<CreditDependent> dependents;

  /// Vendas com parcela em aberto, pelo id da venda.
  final Map<String, CreditSale> sales;
  final CreditStats stats;

  /// Acrescenta o que este terminal fez e a central ainda não devolveu, na ordem em que aconteceu:
  /// compras viram parcelas novas; recebimentos e devoluções abatem como a central abaterá.
  CreditAccount withPending(List<Map<String, dynamic>> events) {
    var states = [...installments];
    final ordered = [...events]..sort((a, b) => '${a['at']}'.compareTo('${b['at']}'));
    for (final event in ordered) {
      final day = saoPauloDay(DateTime.parse('${event['at']}'));
      if (event['kind'] == 'sale') {
        for (final item in (event['installments'] as List? ?? const []).cast<Map<String, dynamic>>()) {
          final cents = ((item['amount'] as num) * 100).round();
          final due = '${item['due_date']}';
          states.add(InstallmentState(
            id: '${event['id']}-${item['number']}',
            number: (item['number'] as num).toInt(),
            saleId: '${event['id']}',
            pending: true,
            dueDate: due,
            amountCents: cents,
            principalOpenCents: cents,
            feeBaseCents: cents,
            feePaidCents: 0,
            interestOpenCents: 0,
            accruedUntil: due,
            lines: [(line: 1, amountCents: cents, openCents: cents)],
          ));
        }
      } else if (event['kind'] == 'receipt') {
        int cents(Object? value) => ((value as num? ?? 0) * 100).round();
        final plan = creditReceiptPlan(
          states,
          [
            for (final line in (event['lines'] as List).cast<Map<String, dynamic>>())
              (installmentId: '${line['installment_id']}', line: (line['line'] as num?)?.toInt()),
          ],
          (event['payments'] as List).cast<Map<String, dynamic>>().fold(0, (sum, payment) => sum + cents(payment['amount'])),
          day,
          policy,
          terms,
          waiveFee: event['waive_fee'] == true,
          waiveInterest: event['waive_interest'] == true,
          discountCents: cents(event['discount']),
          roundingCents: cents(event['rounding']),
        );
        states = creditApplyReceipt(states, plan);
      } else {
        final only = event['installment_ids'];
        states = creditApplyPayment(
          states,
          ((event['amount'] as num) * 100).round(),
          day,
          policy,
          only: only is List ? {for (final id in only) '$id'} : null,
        );
      }
    }
    return CreditAccount(
      accountId: accountId,
      blocked: blocked,
      limitCents: limitCents,
      terms: terms,
      policy: policy,
      installments: states,
      dependents: dependents,
      sales: sales,
      stats: stats,
    );
  }

  CreditSummary summary(String today) {
    var principal = 0;
    var charges = 0;
    String? oldest;
    final positions = <({InstallmentState state, CreditPosition position})>[];
    final ordered = [...installments]..sort((a, b) => a.dueDate.compareTo(b.dueDate));
    for (final state in ordered) {
      final position = creditPosition(state, today, policy);
      positions.add((state: state, position: position));
      principal += position.principalCents;
      charges += position.feeCents + position.interestCents;
      if (state.dueDate.compareTo(today) < 0 && (oldest == null || state.dueDate.compareTo(oldest) < 0)) oldest = state.dueDate;
    }
    final days = oldest == null ? 0 : DateTime.parse(today).difference(DateTime.parse(oldest)).inDays;
    return CreditSummary(
      principalOpenCents: principal,
      chargesOpenCents: charges,
      availableCents: limitCents - principal > 0 ? limitCents - principal : 0,
      overdueDays: days,
      // Bloqueio em 0 dias: desligado (o atraso não bloqueia).
      blockedByOverdue: policy.blockAfterDays > 0 && days > policy.blockAfterDays,
      positions: positions,
    );
  }
}
