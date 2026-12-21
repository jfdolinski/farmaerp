import '../local/local_database.dart' show maskDocument;
import 'credit.dart';
import 'credit_engine.dart';
import 'money.dart';

/// Dia AAAA-MM-DD como DD/MM/AAAA.
String brDay(String day) => day.split('-').reversed.join('/');

int _days(String from, String to) => DateTime.parse(to).difference(DateTime.parse(from)).inDays;

/// Cliente do crediário na tela de recebimento: o cadastro guardado no terminal, o crediário (com o
/// que ainda não subiu) e os números que a central calculou.
class CreditCustomerInfo {
  const CreditCustomerInfo({
    required this.id,
    required this.code,
    required this.name,
    required this.account,
    this.documentMasked,
    this.birthDate,
    this.phone,
    this.address,
    this.abcCurve,
  });

  /// Monta a partir da linha do cliente no terminal (LocalDatabase.customerById).
  static CreditCustomerInfo fromRow(Map<String, Object?> row, CreditAccount account) {
    String? text(Object? value) => value is String && value.trim().isNotEmpty ? value.trim() : null;
    final phones = (row['phones'] as List? ?? const []).cast<Map<String, dynamic>>();
    final addresses = (row['addresses'] as List? ?? const []).cast<Map<String, dynamic>>();
    final place = addresses.isNotEmpty ? addresses.first : row.cast<String, dynamic>();
    final street = [text(place['street']), text(place['street_number'])].whereType<String>().join(', ');
    final city = [text(place['city']), text(place['state'])].whereType<String>().join('/');
    final address = [if (street.isNotEmpty) street, ?text(place['district']), if (city.isNotEmpty) city].join(' - ');
    return CreditCustomerInfo(
      id: row['id']! as String,
      code: row['code']! as int,
      name: row['name']! as String,
      account: account,
      documentMasked: maskDocument(row['document'] as String?),
      birthDate: text(row['birth_date']),
      phone: formatPhone(text(phones.isNotEmpty ? phones.first['number'] : null) ?? text(row['phone'])),
      address: address.isEmpty ? null : address,
      abcCurve: text(row['abc_curve']),
    );
  }

  final String id;
  final int code;
  final String name;
  final CreditAccount account;
  final String? documentMasked;

  /// AAAA-MM-DD.
  final String? birthDate;
  final String? phone;
  final String? address;
  final String? abcCurve;

  String? get groupName => account.stats.groupName;

  /// Idade completa no dia.
  int? ageOn(String today) {
    final birth = birthDate == null ? null : DateTime.tryParse(birthDate!);
    if (birth == null) return null;
    final now = DateTime.parse(today);
    final birthday = now.month > birth.month || (now.month == birth.month && now.day >= birth.day);
    return now.year - birth.year - (birthday ? 0 : 1);
  }

  /// Dias até o próximo aniversário (0: hoje). Quem nasceu em 29/02 faz aniversário em 28/02 nos
  /// anos que não são bissextos.
  int? daysToBirthday(String today) {
    final birth = birthDate == null ? null : DateTime.tryParse(birthDate!);
    if (birth == null) return null;
    final now = DateTime.parse(today);
    DateTime on(int year) {
      final leap = DateTime(year, 2, 29).month == 2;
      return birth.month == 2 && birth.day == 29 && !leap ? DateTime(year, 2, 28) : DateTime(year, birth.month, birth.day);
    }

    var next = on(now.year);
    if (next.isBefore(DateTime(now.year, now.month, now.day))) next = on(now.year + 1);
    return DateTime.utc(next.year, next.month, next.day).difference(DateTime.utc(now.year, now.month, now.day)).inDays;
  }

  /// Score de 0 a 1000 com o que está em aberto agora (veja creditScore).
  int score(CreditSummary summary) => creditScore(
    paidInstallments: account.stats.paidInstallments,
    onTimeInstallments: account.stats.onTimeInstallments,
    overdueDays: summary.overdueDays,
    principalOpenCents: summary.principalOpenCents,
    limitCents: account.limitCents,
  );

  /// Situação do crediário para o operador.
  String situation(CreditSummary summary) {
    if (account.blocked) return 'Bloqueado';
    if (summary.blockedByOverdue) return 'Bloqueado por atraso';
    if (summary.overdueDays > 0) return 'Atrasado ${summary.overdueDays} ${summary.overdueDays == 1 ? 'dia' : 'dias'}';
    return 'Em dia';
  }
}

/// Telefone com DDD: (41) 99999-9999 ou (41) 3333-3333. Fora disso, como veio.
String? formatPhone(String? phone) {
  if (phone == null) return null;
  final digits = phone.replaceAll(RegExp(r'\D'), '');
  if (digits.length == 11) return '(${digits.substring(0, 2)}) ${digits.substring(2, 7)}-${digits.substring(7)}';
  if (digits.length == 10) return '(${digits.substring(0, 2)}) ${digits.substring(2, 6)}-${digits.substring(6)}';
  return phone;
}

/// Colunas da tabela de contas a receber (a de marcar fica fora, na PdvTable).
const creditReceiptColumns = [
  'Vencimento',
  'Parcela',
  'Venda',
  'Data da venda',
  'Loja',
  'Produto',
  'Qtd.',
  'Valor do produto',
  'Valor da parcela',
  'Em aberto',
  'Multa',
  'Juros',
  'Total hoje',
  'Dias de atraso',
  'Situação',
];

/// Colunas de número (alinhadas à direita).
const creditReceiptNumeric = {6, 7, 8, 9, 10, 11, 12, 13};

/// Uma linha da tabela: um produto de uma parcela (ou a parcela inteira, sem o detalhe da venda), com o
/// que ele ainda deve e a parte dele na multa e nos juros.
class CreditReceiptLine {
  const CreditReceiptLine({required this.state, required this.line, required this.totalCents, required this.cells, required this.sortKeys});

  final InstallmentState state;

  /// Linha do produto na venda.
  final int line;

  /// O que o produto deve hoje, com multa e juros: a soma das linhas dá o total marcado.
  final int totalCents;
  final List<String> cells;
  final List<Comparable<dynamic>?> sortKeys;

  String get installmentId => state.id;

  /// Chave do produto na parcela, para marcar.
  String get key => '${state.id}/$line';
}

String _date(DateTime? value) {
  if (value == null) return '';
  final local = value.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.day)}/${two(local.month)}/${local.year}';
}

/// Produtos marcados para o recebimento: a parcela com todos os produtos marcados vai inteira (sem
/// linha), para valer mesmo que a central já tenha outro saldo por produto.
List<CreditReceiptPick> creditReceiptPicks(Iterable<CreditReceiptLine> lines, Set<String> checked) {
  final byInstallment = <String, List<CreditReceiptLine>>{};
  for (final line in lines) {
    if (!line.state.pending) byInstallment.putIfAbsent(line.installmentId, () => []).add(line);
  }
  return [
    for (final entry in byInstallment.entries)
      if (entry.value.every((line) => checked.contains(line.key)))
        (installmentId: entry.key, line: null)
      else
        for (final line in entry.value)
          if (checked.contains(line.key)) (installmentId: entry.key, line: line.line),
  ];
}

/// Linhas da tabela, em ordem de vencimento: cada parcela por produto da venda. "Valor da parcela" é o
/// da parcela inteira; o que está em aberto, a multa, os juros e o total são só do produto. Produto já
/// quitado não aparece.
List<CreditReceiptLine> creditReceiptLines(CreditAccount account, String today) {
  final ordered = [...account.installments]..sort((a, b) {
    final due = a.dueDate.compareTo(b.dueDate);
    if (due != 0) return due;
    final sale = (a.saleId ?? '').compareTo(b.saleId ?? '');
    return sale != 0 ? sale : (a.number ?? 0).compareTo(b.number ?? 0);
  });
  final lines = <CreditReceiptLine>[];
  for (final state in ordered) {
    final position = creditPosition(state, today, account.policy);
    final sale = state.saleId == null ? null : account.sales[state.saleId];
    final late = _days(state.dueDate, today);
    final status = state.pending
        ? 'Aguardando envio'
        : late > 0
        ? 'Vencida'
        : late == 0
        ? 'Vence hoje'
        : 'A vencer';
    final count = sale?.installmentCount ?? 0;
    final number = state.number == null ? '' : (count > 0 ? '${state.number}/$count' : '${state.number}');
    final items = {for (final item in sale?.items ?? const <CreditSaleItem>[]) item.line: item};
    for (final share in creditLinePositions(state, position)) {
      final open = share.line.openCents;
      if (open <= 0) continue;
      final item = items[share.line.line];
      final name = item?.name ?? (state.pending ? 'Venda ainda não enviada' : '');
      final total = open + share.feeCents + share.interestCents;
      lines.add(CreditReceiptLine(
        state: state,
        line: share.line.line,
        totalCents: total,
        cells: [
          brDay(state.dueDate),
          number,
          sale?.code ?? '',
          _date(sale?.soldAt),
          sale?.branchName ?? '',
          name,
          item == null ? '' : formatMilli(item.quantityMilli),
          item == null ? '' : formatCents(share.line.amountCents),
          formatCents(state.amountCents),
          formatCents(open),
          formatCents(share.feeCents),
          formatCents(share.interestCents),
          formatCents(total),
          late > 0 ? '$late' : '',
          status,
        ],
        sortKeys: [
          state.dueDate,
          state.number,
          sale?.code,
          sale?.soldAt?.toIso8601String(),
          sale?.branchName.toLowerCase(),
          name.toLowerCase(),
          item?.quantityMilli,
          item == null ? null : share.line.amountCents,
          state.amountCents,
          open,
          share.feeCents,
          share.interestCents,
          total,
          late > 0 ? late : 0,
          status.toLowerCase(),
        ],
      ));
    }
  }
  return lines;
}
