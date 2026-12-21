import 'dart:convert';
import 'dart:io';

import 'package:farmaerp_pdv/pos/credit_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Os mesmos casos que conferem as funções do banco (app.credit_*): o PDV e a central precisam dar
/// os mesmos vencimentos, encargos e abatimentos, centavo a centavo.
void main() {
  final cases = jsonDecode(File('../../packages/credit-cases/cases.json').readAsStringSync()) as Map<String, dynamic>;
  int cents(Object? value) => ((value as num) * 100).round();

  for (final item in (cases['schedule'] as List).cast<Map<String, dynamic>>()) {
    test('vencimentos: ${item['name']}', () {
      final result = creditSchedule(
        CreditTerms.fromJson(item['terms'] as Map<String, dynamic>),
        item['sold_on'] as String,
        cents(item['amount']),
        item['count'] as int,
      );
      expect(
        [for (final i in result) {'number': i.number, 'due_date': i.dueDate, 'amount': i.amountCents}],
        [
          for (final e in (item['expected'] as List).cast<Map<String, dynamic>>())
            {'number': e['number'], 'due_date': e['due_date'], 'amount': cents(e['amount'])},
        ],
      );
    });
  }

  for (final item in (cases['position'] as List).cast<Map<String, dynamic>>()) {
    test('encargos: ${item['name']}', () {
      final state = InstallmentState.fromJson({'id': 'x', ...item['state'] as Map<String, dynamic>});
      final position = creditPosition(state, item['at'] as String, CreditPolicy.fromJson(item['policy'] as Map<String, dynamic>));
      final expected = item['expected'] as Map<String, dynamic>;
      expect(
        [position.feeCents, position.interestCents, position.principalCents],
        [cents(expected['fee']), cents(expected['interest']), cents(expected['principal'])],
      );
    });
  }

  for (final item in (cases['score'] as List).cast<Map<String, dynamic>>()) {
    test('score: ${item['name']}', () {
      final score = creditScore(
        paidInstallments: item['paid_installments'] as int,
        onTimeInstallments: item['on_time_installments'] as int,
        overdueDays: item['overdue_days'] as int,
        principalOpenCents: cents(item['principal_open']),
        limitCents: cents(item['credit_limit']),
      );
      expect(score, item['expected']);
    });
  }

  for (final item in (cases['allocate'] as List).cast<Map<String, dynamic>>()) {
    test('abatimento: ${item['name']}', () {
      final states = [for (final s in (item['states'] as List).cast<Map<String, dynamic>>()) InstallmentState.fromJson(s)];
      final result = creditAllocate(states, cents(item['amount']), item['at'] as String, CreditPolicy.fromJson(item['policy'] as Map<String, dynamic>));
      final expected = item['expected'] as Map<String, dynamic>;
      expect(
        [for (final a in result.allocations) [a.id, a.feeCents, a.interestCents, a.principalCents, a.interestOpenAfterCents]],
        [
          for (final e in (expected['allocations'] as List).cast<Map<String, dynamic>>())
            [e['id'], cents(e['fee']), cents(e['interest']), cents(e['principal']), cents(e['interest_open_after'])],
        ],
      );
      expect(result.excessCents, cents(expected['excess']));
    });
  }

  for (final item in (cases['next_due'] as List).cast<Map<String, dynamic>>()) {
    test('próxima data: ${item['name']}', () {
      expect(creditNextDue(CreditTerms.fromJson(item['terms'] as Map<String, dynamic>), item['after'] as String), item['expected']);
    });
  }
  for (final item in (cases['receipt'] as List).cast<Map<String, dynamic>>()) {
    test('recebimento: ${item['name']}', () {
      final options = item['options'] as Map<String, dynamic>;
      final plan = creditReceiptPlan(
        [for (final s in (item['states'] as List).cast<Map<String, dynamic>>()) InstallmentState.fromJson(s)],
        [
          for (final pick in (options['lines'] as List).cast<Map<String, dynamic>>())
            (installmentId: pick['installment_id'] as String, line: pick['line'] as int?),
        ],
        cents(item['paid']),
        item['at'] as String,
        CreditPolicy.fromJson(item['policy'] as Map<String, dynamic>),
        CreditTerms.fromJson(item['terms'] as Map<String, dynamic>),
        waiveFee: options['waive_fee'] == true,
        waiveInterest: options['waive_interest'] == true,
        discountCents: cents(options['discount'] ?? 0),
        roundingCents: cents(options['rounding'] ?? 0),
      );
      num reais(int value) => value / 100;
      Map<String, Object?> part(CreditReceiptPart part) => {
        'fee': reais(part.feeCents),
        'interest': reais(part.interestCents),
        'lines': {for (final line in part.lineCents.entries) '${line.key}': reais(line.value)},
      };
      expect({
        'total': reais(plan.totalCents),
        'waived_fee': reais(plan.waivedFeeCents),
        'waived_interest': reais(plan.waivedInterestCents),
        'discount': reais(plan.discountCents),
        'rounding': reais(plan.roundingCents),
        'due': reais(plan.dueCents),
        'applied': reais(plan.appliedCents),
        'excess': reais(plan.excessCents),
        'installments': [
          for (final i in plan.installments)
            {
              'id': i.id,
              'due_date': i.dueDate,
              'new_due_date': i.newDueDate,
              'waiver': part(i.waiver),
              'discount': part(i.discount),
              'rounding': part(i.rounding),
              'payment': part(i.payment),
              'fee_open_after': i.feeOpenAfterCents == null ? null : reais(i.feeOpenAfterCents!),
              'interest_open_after': reais(i.interestOpenAfterCents),
              'principal_open_after': reais(i.principalOpenAfterCents),
              'accrued_on': i.accruedOn,
            },
        ],
      }, item['expected']);
    });
  }

  test('recebimento pelo caminho antigo numa parcela com multa que sobrou', () {
    const policy = CreditPolicy(lateFeeHundredths: 200, monthlyInterestHundredths: 100);
    const state = InstallmentState(id: 'a', dueDate: '2027-02-10', amountCents: 5000, principalOpenCents: 2000, feeBaseCents: 0, feePaidCents: 0, interestOpenCents: 30, accruedUntil: '2027-01-15', feeOpenCents: 40);
    final after = creditApplyPayment([state], 50, '2027-01-20', policy).single;
    expect([after.feeOpenCents, after.interestOpenCents, after.principalOpenCents, after.accruedUntil], [0, 20, 2000, '2027-01-15']);
  });

  test('recebimento aplicado: o que fica em aberto, com os juros contados até a data', () {
    const policy = CreditPolicy(lateFeeHundredths: 200, monthlyInterestHundredths: 100);
    final states = [
      const InstallmentState(id: 'a', dueDate: '2026-12-10', amountCents: 5000, principalOpenCents: 5000, feeBaseCents: 5000, feePaidCents: 0, interestOpenCents: 0, accruedUntil: '2026-12-10'),
      const InstallmentState(id: 'b', dueDate: '2027-01-10', amountCents: 5000, principalOpenCents: 5000, feeBaseCents: 5000, feePaidCents: 0, interestOpenCents: 0, accruedUntil: '2027-01-10'),
    ];
    final after = creditApplyPayment(states, 120, '2027-01-09', policy);
    expect(after.first.feePaidCents, 100);
    expect(after.first.interestOpenCents, 30);
    expect(after.first.accruedUntil, '2027-01-09');
    final paid = creditApplyPayment(states, 10000, '2026-12-01', policy);
    expect(paid, isEmpty);
    final early = creditApplyPayment(states, 2000, '2026-12-01', policy);
    expect([early.first.principalOpenCents, early.first.feeBaseCents], [3000, 3000]);
  });
}
