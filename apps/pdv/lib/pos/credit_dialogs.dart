import 'dart:math' as math;

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../face/face_widgets.dart';
import '../local/local_database.dart' show LocalPaymentForm;
import '../scan/scan_dialog.dart';
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_theme.dart';
import '../ui/qr_code.dart';
import 'cash.dart';
import 'credit.dart';
import 'credit_edit_dialogs.dart';
import 'credit_engine.dart';
import 'credit_receipt.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pix.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart' show ReleaseDialog;
import 'remote_release.dart';
import 'reason_field.dart';

final _moneyInput = [FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')), LengthLimitingTextInputFormatter(13)];

Widget _notice(BuildContext context, PosController controller) {
  final notice = controller.notice;
  if (notice == null) return const SizedBox.shrink();
  return Container(
    key: const Key('credit-notice'),
    width: double.infinity,
    padding: const EdgeInsets.all(8),
    margin: const EdgeInsets.only(bottom: 8),
    color: Theme.of(context).colorScheme.errorContainer,
    child: Text('${notice.message} ${notice.action}'),
  );
}

/// Recebimento de parcelas do crediário, em qualquer loja. Abre no cliente do atendimento (se ele
/// tiver crediário); senão, na lista dos clientes com crediário. No cliente: os números em cartões e
/// as contas a receber por produto, em ordem de vencimento; o operador marca os produtos e aperta F10
/// para as formas de pagamento. Sai o comprovante.
Future<void> showCreditReceiptDialog(BuildContext context, PosController controller) {
  controller.clearNotice();
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'recebimento-crediario'), builder: (_) => _CreditReceiptDialog(controller: controller));
}

class _CreditReceiptDialog extends StatefulWidget {
  const _CreditReceiptDialog({required this.controller});

  final PosController controller;

  @override
  State<_CreditReceiptDialog> createState() => _CreditReceiptDialogState();
}

class _CreditReceiptDialogState extends State<_CreditReceiptDialog> {
  final _search = TextEditingController();
  final _focus = FocusNode();
  String? _customerId;

  /// Produtos desmarcados (CreditReceiptLine.key): todos vêm marcados; os das parcelas novas
  /// (reparcelamento, débito) também.
  final _unchecked = <String>{};

  /// Venda lida na promissória: só as parcelas dela vêm marcadas (nulo: todas).
  String? _saleId;

  /// Clientes com a venda digitada, quando o número existe em mais de uma loja.
  List<({String customerId, String saleId})> _saleMatches = const [];
  String? _error;

  /// O que a tela mostra do cliente, montado uma vez por versão do cliente (o controller devolve o
  /// mesmo objeto enquanto nada muda) e por dia: redesenhar não recalcula as parcelas.
  ({CreditCustomerInfo info, String today, CreditSummary summary, List<CreditReceiptLine> lines})? _view;

  ({CreditCustomerInfo info, String today, CreditSummary summary, List<CreditReceiptLine> lines}) _viewOf(CreditCustomerInfo info, String today) {
    final view = _view;
    if (view != null && identical(view.info, info) && view.today == today) return view;
    return _view = (info: info, today: today, summary: info.account.summary(today), lines: creditReceiptLines(info.account, today));
  }

  List<CreditReceiptLine> get _lines => _view?.lines ?? const <CreditReceiptLine>[];

  /// Produtos marcados: os que podem ser recebidos e não foram desmarcados.
  Set<String> get _checked => {
    for (final line in _lines)
      if (!line.state.pending && !_unchecked.contains(line.key) && (_saleId == null || line.state.saleId == _saleId)) line.key,
  };

  /// Parcelas com algum produto marcado, para as ações que valem para a parcela inteira.
  Set<String> get _checkedInstallments {
    final checked = _checked;
    return {for (final line in _lines) if (checked.contains(line.key)) line.installmentId};
  }

  /// Alguma parcela está marcada só em parte?
  bool get _partial => creditReceiptPicks(_lines, _checked).any((pick) => pick.line != null);

  /// Marcar um produto marca todos os da mesma nota e parcela; desmarcar tira só ele.
  void _toggle(CreditReceiptLine line) => setState(() {
    _error = null;
    _keepOnlySale();
    if (_unchecked.contains(line.key)) {
      _unchecked.removeAll([for (final other in _lines) if (other.installmentId == line.installmentId) other.key]);
    } else {
      _unchecked.add(line.key);
    }
  });

  @override
  void initState() {
    super.initState();
    _customerId = widget.controller.creditReceiptCustomerId;
  }

  @override
  void dispose() {
    _search.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Ao marcar ou desmarcar à mão, a escolha da venda vira a lista de desmarcados e segue normal.
  void _keepOnlySale() {
    final sale = _saleId;
    if (sale == null) return;
    _saleId = null;
    _unchecked.addAll([for (final line in _lines) if (line.state.saleId != sale) line.key]);
  }

  /// Número de venda (2-000123) no campo de busca.
  static final _saleCode = RegExp(r'^\d+-\d{6,}$');

  void _onSearch(String text) => setState(() {
    _error = null;
    final code = text.trim();
    _saleMatches = _saleCode.hasMatch(code) ? widget.controller.database.creditSalesByCode(code) : const [];
  });

  /// Enter (ou o leitor): a venda abre o cliente dela; o nome ou código, o único da lista.
  void _submitSearch(List<CreditCustomerInfo> customers) {
    final code = _search.text.trim();
    if (!_saleCode.hasMatch(code)) {
      if (customers.length == 1) _choose(customers.single.id);
      return;
    }
    _onSearch(code);
    // Só as que ainda têm parcela em aberto.
    final open = [
      for (final match in _saleMatches)
        if (widget.controller.creditCustomerInfo(match.customerId)?.account.installments.any((item) => item.saleId == match.saleId) ?? false) match,
    ];
    if (open.length == 1) {
      _choose(open.single.customerId, saleId: open.single.saleId);
    } else if (open.isEmpty) {
      setState(() => _error = 'A venda $code não tem parcela em aberto neste terminal. Ela pode já estar quitada ou não ser do crediário.');
    } else {
      setState(() => _error = 'A venda $code existe em mais de uma loja. Escolha o cliente.');
    }
  }

  void _choose(String customerId, {String? saleId}) {
    setState(() {
      _customerId = customerId;
      _saleId = saleId;
      _saleMatches = const [];
      _search.clear();
      _unchecked.clear();
      _error = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  Future<void> _pay(CreditCustomerInfo info) async {
    final checked = _checked;
    if (checked.isEmpty) {
      final display = ErrorDisplay.fromCode('FA296');
      setState(() => _error = '${display.message} ${display.action}');
      return;
    }
    setState(() => _error = null);
    final done = await showCreditPaymentDialog(context, widget.controller, info, creditReceiptPicks(_lines, checked));
    if (done && mounted) Navigator.of(context).pop();
  }

  Widget _customerList(PosController controller) {
    final today = controller.creditToday;
    final bySale = _saleCode.hasMatch(_search.text.trim());
    final customers = bySale
        ? [for (final id in {for (final match in _saleMatches) match.customerId}) ?controller.creditCustomerInfo(id)]
        : controller.creditReceiptCustomers(_search.text);
    void choose(String id) =>
        _choose(id, saleId: bySale ? _saleMatches.where((match) => match.customerId == id).firstOrNull?.saleId : null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        TextField(
          key: const Key('credit-search'),
          controller: _search,
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Cliente (nome ou código) ou número da venda',
            prefixIcon: ScanIcon.orNull(
              context,
              onCode: (code) {
                _search.text = code;
                _onSearch(code);
                // Só a venda da promissória abre direto; outro código filtra a lista.
                if (_saleCode.hasMatch(code)) _submitSearch(const []);
              },
            ),
          ),
          onChanged: _onSearch,
          onSubmitted: (_) => _submitSearch(customers),
        ),
        if (_error != null)
          Container(
            key: const Key('credit-search-error'),
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            color: Theme.of(context).colorScheme.errorContainer,
            child: Text(_error!),
          ),
        Expanded(
          child: PdvTable(
            key: const Key('credit-customers'),
            layoutKey: 'credit.customers',
            title: 'Clientes com crediário',
            empty: 'Nenhum cliente com crediário encontrado neste terminal.',
            fill: true,
            sortable: true,
            columns: const ['Código', 'Nome', 'CPF/CNPJ', 'Idade', 'Telefone', 'Endereço', 'Curva ABC', 'Grupo', 'Em aberto', 'Score', 'Situação'],
            numeric: const {0, 3, 8, 9},
            rowKeys: [for (final info in customers) Key('credit-customer-${info.code}')],
            onSelect: (row) => choose(customers[row].id),
            rows: [
              for (final info in customers)
                () {
                  final summary = info.account.summary(today);
                  final age = info.ageOn(today);
                  return [
                    '${info.code}',
                    info.name,
                    info.documentMasked ?? '',
                    age == null ? '' : '$age',
                    info.phone ?? '',
                    info.address ?? '',
                    info.abcCurve ?? '',
                    info.groupName ?? '',
                    formatCents(summary.totalOpenCents),
                    '${info.score(summary)}',
                    info.situation(summary),
                  ];
                }(),
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _figures(PosController controller, CreditCustomerInfo info, CreditSummary summary, Set<String> checked) {
    final selected = [for (final line in _lines) if (checked.contains(line.key)) line];
    final today = controller.creditToday;
    final stats = info.account.stats;
    final overdue = [for (final item in summary.positions) if (item.state.dueDate.compareTo(today) < 0) item];
    final upcoming = [for (final item in summary.positions) if (item.state.dueDate.compareTo(today) >= 0) item];
    int total(List<({InstallmentState state, CreditPosition position})> items) =>
        items.fold(0, (sum, item) => sum + item.position.totalCents);
    String count(int n) => '$n ${n == 1 ? 'parcela' : 'parcelas'}';
    final days = stats.avgPaymentDays;
    final birthday = info.daysToBirthday(today);
    final situation = info.situation(summary);
    final score = info.score(summary);
    return [
      PdvFigure(
        key: const Key('credit-figure-payment-time'),
        label: 'Tempo médio de pagamento',
        value: days == null
            ? 'Sem histórico'
            : days.abs() < 0.05
            ? 'No vencimento'
            : '${formatDays(days.abs())} ${days > 0 ? 'depois' : 'antes'}',
        detail: days == null ? 'Nenhuma parcela paga em 12 meses' : '${count(stats.paidInstallments)} pagas em 12 meses',
        muted: days == null,
        warning: days != null && days > 0,
      ),
      PdvFigure(
        key: const Key('credit-figure-open'),
        label: 'Total a pagar',
        value: formatCents(summary.totalOpenCents),
        detail: count(summary.positions.length),
      ),
      PdvFigure(
        key: const Key('credit-figure-selected'),
        label: 'Total selecionado',
        value: formatCents(selected.fold(0, (sum, line) => sum + line.totalCents)),
        detail: '${selected.length} ${selected.length == 1 ? 'produto' : 'produtos'} de ${count({for (final line in selected) line.installmentId}.length)}',
        accent: checked.isEmpty ? null : PdvColors.ok,
      ),
      PdvFigure(
        key: const Key('credit-figure-overdue'),
        label: 'Vencidas',
        value: formatCents(total(overdue)),
        detail: count(overdue.length),
        warning: overdue.isNotEmpty,
      ),
      PdvFigure(key: const Key('credit-figure-upcoming'), label: 'A vencer', value: formatCents(total(upcoming)), detail: count(upcoming.length)),
      PdvFigure(
        key: const Key('credit-figure-curve'),
        label: 'Curva ABC',
        value: info.abcCurve ?? 'Sem curva',
        muted: info.abcCurve == null,
        detail: info.groupName == null ? null : 'Grupo ${info.groupName}',
      ),
      PdvFigure(
        key: const Key('credit-figure-birthday'),
        label: 'Aniversário',
        value: birthday == null
            ? 'Sem data'
            : birthday == 0
            ? 'Hoje'
            : 'Em $birthday ${birthday == 1 ? 'dia' : 'dias'}',
        muted: birthday == null,
        detail: info.birthDate == null ? null : '${brDay(info.birthDate!).substring(0, 5)} · ${info.ageOn(today)} anos',
      ),
      PdvFigure(
        key: const Key('credit-figure-score'),
        label: 'Score',
        value: '$score · ${creditScoreBand(score)}',
        warning: score < 400,
        detail: stats.paidInstallments == 0 ? 'Cliente novo' : 'Pontualidade e uso do limite',
      ),
      PdvFigure(
        key: const Key('credit-figure-situation'),
        label: 'Situação',
        value: situation,
        warning: situation != 'Em dia',
        detail: 'Limite ${formatCents(info.account.limitCents)}',
      ),
      PdvFigure(
        key: const Key('credit-figure-ticket'),
        label: 'Ticket médio',
        value: stats.avgTicketCents == null ? 'Sem compras' : formatCents(stats.avgTicketCents!),
        muted: stats.avgTicketCents == null,
        detail: '${stats.salesCount} ${stats.salesCount == 1 ? 'compra' : 'compras'} em 12 meses',
      ),
    ];
  }

  Widget _customer(PosController controller, CreditCustomerInfo info) {
    final view = _viewOf(info, controller.creditToday);
    final summary = view.summary;
    final lines = view.lines;
    final checked = _checked;
    final figures = _figures(controller, info, summary, checked);
    return LayoutBuilder(builder: (context, room) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _notice(context, controller),
        // Em tela baixa ou estreita os cartões rolam, para sobrar lugar para a tabela.
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: math.max(80, room.maxHeight - 240)),
          child: SingleChildScrollView(
            child: PdvFigureGrid(
              children: [
                for (var i = 0; i < figures.length; i += 1) PdvAppear(delay: PdvMotion.stagger * i, child: figures[i]),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (_error != null)
          Container(
            key: const Key('credit-receipt-error'),
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            margin: const EdgeInsets.only(bottom: 8),
            color: Theme.of(context).colorScheme.errorContainer,
            child: Text(_error!),
          ),
        Expanded(
          child: PdvTable(
            key: const Key('credit-receivable'),
            layoutKey: 'credit.receivable',
            title: 'Contas a receber',
            empty: 'Nada em aberto no crediário.',
            fill: true,
            sortable: true,
            columns: creditReceiptColumns,
            numeric: creditReceiptNumeric,
            rows: [for (final line in lines) line.cells],
            sortKeys: [for (final line in lines) line.sortKeys],
            checked: {
              for (var i = 0; i < lines.length; i += 1)
                if (checked.contains(lines[i].key)) i,
            },
            checkEnabled: (row) => !lines[row].state.pending,
            checkKeys: [for (var i = 0; i < lines.length; i += 1) Key('credit-check-$i')],
            onCheck: (row) => _toggle(lines[row]),
            onCheckAll: _checkAll,
          ),
        ),
      ],
    ));
  }

  /// Marca todas (as que podem ser recebidas) ou desmarca todas.
  void _checkAll(bool all) => setState(() {
    _error = null;
    _saleId = null;
    _unchecked.clear();
    if (!all) _unchecked.addAll([for (final line in _lines) line.key]);
  });

  /// Depois de uma ação do crediário: a central devolveu o cliente; as parcelas novas já vêm marcadas.
  void _edited(bool done) {
    if (done && mounted) setState(() => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final id = _customerId;
        final info = id == null ? null : controller.creditCustomerInfo(id);
        if (info == null) {
          return PdvWindow(
            key: const Key('credit-receipt-dialog'),
            title: 'Receber crediário',
            subtitle: 'Escolha o cliente: aparecem os clientes com crediário neste terminal.',
            scroll: false,
            content: _customerList(controller),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
            ],
          );
        }
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.f10): () => _pay(info),
          },
          child: Focus(
            focusNode: _focus,
            autofocus: true,
            child: PdvWindow(
              key: const Key('credit-receipt-dialog'),
              title: 'Receber crediário de ${info.name}',
              subtitle: info.phone == null && info.address == null ? null : [?info.phone, ?info.address].join(' · '),
              tags: [
                'Código ${info.code}',
                ?info.documentMasked,
                if (info.ageOn(controller.creditToday) case final age?) '$age anos',
              ],
              scroll: false,
              content: _customer(controller, info),
              actions: [
                TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
                TextButton(
                  key: const Key('credit-other-customer'),
                  onPressed: () => setState(() {
                    _customerId = null;
                    _saleId = null;
                    _unchecked.clear();
                    _error = null;
                  }),
                  child: const Text('Outro cliente'),
                ),
                TextButton(
                  key: const Key('credit-check-toggle'),
                  onPressed: () => _checkAll(_checked.isEmpty),
                  child: Text(_checked.isEmpty ? 'Marcar todas' : 'Desmarcar todas'),
                ),
                if (controller.canEditCredit) ...[
                  TextButton(
                    key: const Key('credit-change-due'),
                    onPressed: controller.busy ? null : () async => _edited(await showCreditDueDateDialog(context, controller, info, _checkedInstallments, partial: _partial)),
                    child: const Text('Alterar vencimento'),
                  ),
                  TextButton(
                    key: const Key('credit-renegotiate'),
                    onPressed: controller.busy || _checked.isEmpty
                        ? null
                        : () async => _edited(await showCreditRenegotiationDialog(context, controller, info, _checkedInstallments, partial: _partial)),
                    child: const Text('Reparcelar marcadas'),
                  ),
                  TextButton(
                    key: const Key('credit-debit'),
                    onPressed: controller.busy ? null : () async => _edited(await showCreditDebitDialog(context, controller, info)),
                    child: const Text('Lançar débito'),
                  ),
                ],
                FilledButton(
                  key: const Key('credit-pay'),
                  onPressed: controller.busy ? null : () => _pay(info),
                  child: const Text('Formas de pagamento (F10)'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Dias com uma casa quando quebrado: "3 dias", "2,5 dias", "1 dia".
String formatDays(double days) {
  final whole = days == days.roundToDouble();
  final text = whole ? days.round().toString() : days.toStringAsFixed(1).replaceAll('.', ',');
  return '$text ${whole && days.round() == 1 ? 'dia' : 'dias'}';
}

/// Formas de pagamento do recebimento, como na venda: lança uma ou mais formas (dinheiro com troco,
/// cartão com bandeira e autorização, Pix com QR Code). Antes, dá para retirar multa e juros, dar
/// desconto e arredondar para baixo; acima do que o operador pode, um supervisor libera. Lançado o que
/// cobre o total, recebe na hora; com menos, mostra como fica a amortização e confirma. Devolve
/// verdadeiro se recebeu.
Future<bool> showCreditPaymentDialog(
  BuildContext context,
  PosController controller,
  CreditCustomerInfo info,
  List<CreditReceiptPick> picks,
) async =>
    await showDialog<bool>(
      context: context,
      routeSettings: const RouteSettings(name: 'pagamento-crediario'),
      builder: (_) => _CreditPaymentDialog(controller: controller, info: info, picks: picks),
    ) ??
    false;

class _CreditPaymentDialog extends StatefulWidget {
  const _CreditPaymentDialog({required this.controller, required this.info, required this.picks});

  final PosController controller;
  final CreditCustomerInfo info;
  final List<CreditReceiptPick> picks;

  @override
  State<_CreditPaymentDialog> createState() => _CreditPaymentDialogState();
}

class _CreditPaymentDialogState extends State<_CreditPaymentDialog> {
  final _amount = TextEditingController();
  final _brand = TextEditingController();
  final _authorization = TextEditingController();
  final _amountFocus = FocusNode();
  final _payments = <CreditReceiptPayment>[];
  String _method = 'cash';
  LocalPaymentForm? _form;
  String? _error;

  // Abatimentos: multa e juros, desconto (percentual ou reais) e o valor redondo a cobrar.
  bool _waiveFee = false;
  bool _waiveInterest = false;
  bool _discountInPercent = true;
  final _discount = TextEditingController();
  final _rounding = TextEditingController();
  Map<CreditAbatementKind, CreditAbatementRelease> _releases = const {};

  /// Cliente com o que mudou enquanto a janela está aberta (a sincronização pode trazer outro saldo).
  CreditCustomerInfo get _info => widget.controller.creditCustomerInfo(widget.info.id) ?? widget.info;

  /// Os abatimentos digitados, em centavos, e o que está errado neles (nesse caso o valor não entra).
  ({CreditAbatement abatement, int beforeRoundingCents, String? error}) get _typed {
    final base = widget.controller.creditPlanOf(
      _info.account,
      picks: widget.picks,
      abatement: CreditAbatement(waiveFee: _waiveFee, waiveInterest: _waiveInterest),
    ).dueCents;
    String? error;
    var discount = 0;
    if (_discount.text.trim().isNotEmpty) {
      final value = parseCents(_discount.text);
      final cents = value == null ? null : (_discountInPercent ? base * value ~/ 10000 : value);
      if (cents == null) {
        error = _discountInPercent ? 'Digite o percentual do desconto, por exemplo 5 ou 7,5.' : 'Digite o desconto, por exemplo 10,00.';
      } else if (cents >= base && cents > 0) {
        error = 'O desconto precisa ser menor que ${formatCents(base)}.';
      } else {
        discount = cents;
      }
    }
    final before = base - discount;
    var rounding = 0;
    if (_rounding.text.trim().isNotEmpty) {
      final target = parseCents(_rounding.text);
      if (target == null || target <= 0 || target > before) {
        error ??= 'Arredonde para um valor até ${formatCents(before)}.';
      } else {
        rounding = before - target;
      }
    }
    return (
      abatement: CreditAbatement(waiveFee: _waiveFee, waiveInterest: _waiveInterest, discountCents: discount, roundingCents: rounding),
      beforeRoundingCents: before,
      error: error,
    );
  }

  CreditReceiptPlan _planFor(int paidCents) =>
      widget.controller.creditPlanOf(_info.account, picks: widget.picks, paidCents: paidCents, abatement: _typed.abatement);

  List<CreditAbatementKind> get _needs => widget.controller.creditAbatementNeeds(_planFor(0), _releases);

  /// Muda um abatimento: o arredondamento digitado valia para o total de antes; o valor a receber
  /// acompanha o total novo, a não ser que o operador já tenha digitado um pagamento menor.
  void _changeAbatement(VoidCallback change, {bool keepRounding = false}) {
    final before = _remainingCents;
    setState(() {
      change();
      if (!keepRounding) _rounding.clear();
      _error = null;
    });
    final typed = parseCents(_amount.text);
    if (typed == null || typed == before || typed > _remainingCents) {
      _amount.text = formatCents(_remainingCents).replaceFirst(r'R$ ', '');
    }
    _syncPix();
  }

  /// Supervisor libera o que passa do que o operador pode. Falso: não liberou.
  Future<bool> _release() async {
    final controller = widget.controller;
    final plan = _planFor(0);
    final kinds = controller.creditAbatementNeeds(plan, _releases);
    if (kinds.isEmpty) return true;
    controller.clearNotice();
    final ask = controller.creditAbatementAsk(kinds, plan);
    await showDialog<bool>(
      context: context,
      routeSettings: const RouteSettings(name: 'liberacao'),
      builder: (_) => ReleaseDialog(
        controller: controller,
        title: 'Liberar abatimento do crediário',
        message: '${controller.creditAbatementSummary(kinds, plan)}.',
        needsSupervisor: true,
        supervisorHint: 'Passa do que o seu perfil pode: chame um supervisor para liberar.',
        confirmLabel: 'Liberar',
        remote: (permission: ask.permission, description: releaseSummary(ask.description), limitType: ask.limitType, value: ask.value),
        onConfirm: (code, pin) async {
          final released = await controller.releaseCreditAbatements(kinds, plan, code, pin);
          if (released == null) return false;
          _releases = {..._releases, ...released};
          return true;
        },
      ),
    );
    if (!mounted) return false;
    controller.clearNotice();
    setState(() {});
    _syncPix();
    return _needs.isEmpty;
  }

  /// Formas cadastradas que valem no recebimento (dinheiro, cartões e Pix).
  List<LocalPaymentForm> get _forms => [
    for (final form in widget.controller.paymentForms)
      if (countedMethods.containsKey(form.kind)) form,
  ];

  int get _dueCents => _planFor(0).dueCents;
  int get _paidCents => _payments.fold(0, (sum, payment) => sum + payment.amountCents);
  int get _remainingCents => _dueCents - _paidCents > 0 ? _dueCents - _paidCents : 0;

  @override
  void initState() {
    super.initState();
    final forms = _forms;
    if (forms.isNotEmpty) _pick(forms.firstWhere((form) => form.kind == 'cash', orElse: () => forms.first));
    _fillRemaining();
    _amount.addListener(() {
      if (_form?.pixQrCode == true && mounted) {
        setState(() {});
        _syncPix();
      }
    });
  }

  @override
  void dispose() {
    _amount.dispose();
    _discount.dispose();
    _rounding.dispose();
    _brand.dispose();
    _authorization.dispose();
    _amountFocus.dispose();
    // Saiu do pagamento: o tablet deixa de mostrar o QR.
    widget.controller.pixCharge = null;
    super.dispose();
  }

  void _pick(LocalPaymentForm form) {
    _form = form;
    _method = form.kind;
    _brand.text = form.cardBrand ?? '';
    _error = null;
    _syncPix();
  }

  void _fillRemaining() {
    _amount.text = formatCents(_remainingCents).replaceFirst('R\$ ', '');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _amountFocus.requestFocus();
      selectAllText(_amount);
    });
  }

  PixCharge? _pixCharge() {
    final form = _form;
    if (form == null || !form.pixQrCode) return null;
    // Sem a liberação, o cliente não vê o QR Code com o valor abatido.
    if (_typed.error != null || _needs.isNotEmpty) return null;
    final cents = parseCents(_amount.text);
    if (cents == null || cents <= 0) return null;
    return PixCharge(key: form.pixKey!, receiver: form.pixName!, city: form.pixCity!, cents: cents, txid: widget.controller.pixTxid);
  }

  void _syncPix() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controller.showPix(_pixCharge());
    });
  }

  bool get _card => _method == 'credit_card' || _method == 'debit_card';

  Future<void> _add() async {
    final cents = parseCents(_amount.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = 'Digite o valor recebido, por exemplo 50,00.');
      return;
    }
    if (_form?.asksAuthorization == true && _authorization.text.trim().isEmpty) {
      setState(() => _error = 'Digite o código de autorização da maquininha.');
      return;
    }
    if (_payments.length >= PosController.maxCreditPayments) {
      setState(() => _error = 'Cada recebimento aceita até ${PosController.maxCreditPayments} formas de pagamento.');
      return;
    }
    if (!await _abatementReady()) return;
    final next = [
      ..._payments,
      (method: _method, amountCents: cents, cardBrand: _card ? _brand.text : null, authorizationCode: _authorization.text),
    ];
    // Só o dinheiro pode passar do devido (vira troco).
    if (widget.controller.creditChangeCents(_dueCents, next) == null) {
      final display = ErrorDisplay.fromCode('FA844');
      setState(() => _error = '${display.message} ${display.action}');
      return;
    }
    setState(() {
      _payments
        ..clear()
        ..addAll(next);
      _error = null;
      _authorization.clear();
      _brand.text = _form?.cardBrand ?? '';
    });
    if (_paidCents >= _dueCents) {
      await _receive();
    } else {
      _fillRemaining();
    }
  }

  /// Os abatimentos estão certos e liberados?
  Future<bool> _abatementReady() async {
    final error = _typed.error;
    if (error != null) {
      setState(() => _error = error);
      return false;
    }
    return _release();
  }

  Future<void> _receive() async {
    if (_payments.isEmpty) {
      await _add();
      return;
    }
    if (!await _abatementReady() || !mounted) return;
    final due = _dueCents;
    if (_paidCents < due) {
      final confirmed = await showDialog<bool>(
        context: context,
        routeSettings: const RouteSettings(name: 'amortizacao'),
        builder: (_) => _AmortizationDialog(info: _info, plan: _planFor(_paidCents), today: widget.controller.creditToday),
      );
      if (confirmed != true || !mounted) return;
    }
    final done = await widget.controller.receiveCreditPayments(
      customerId: widget.info.id,
      payments: [..._payments],
      picks: widget.picks,
      abatement: _typed.abatement,
      releases: _releases,
      expectedDueCents: due,
    );
    if (!mounted) return;
    if (done) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {});
    }
  }

  String _label(CreditReceiptPayment payment) => countedMethods[payment.method] ?? payment.method;

  /// Total marcado, o que foi abatido e o total a pagar, com os campos dos abatimentos.
  List<Widget> _abatements(BuildContext context) {
    final controller = widget.controller;
    final plan = _planFor(0);
    final base = controller.creditPlanOf(
      _info.account,
      picks: widget.picks,
      abatement: const CreditAbatement(waiveFee: true, waiveInterest: true),
    );
    final typed = _typed;
    final whole = typed.beforeRoundingCents - typed.beforeRoundingCents % 100;
    final needs = _needs;
    final titles = Theme.of(context).textTheme.titleMedium;
    Widget cut(String key, String label, int cents) => Row(
      key: Key(key),
      children: [Expanded(child: Text(label)), Text('- ${formatCents(cents)}')],
    );
    return [
      Text('Selecionado: ${formatCents(plan.totalCents)}', key: const Key('credit-pay-selected'), style: titles),
      if (base.waivedFeeCents + base.waivedInterestCents > 0)
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (base.waivedFeeCents > 0)
              FilterChip(
                key: const Key('credit-waive-fee'),
                label: Text('Retirar multa (${formatCents(base.waivedFeeCents)})'),
                selected: _waiveFee,
                onSelected: (value) => _changeAbatement(() => _waiveFee = value),
              ),
            if (base.waivedInterestCents > 0)
              FilterChip(
                key: const Key('credit-waive-interest'),
                label: Text('Retirar juros (${formatCents(base.waivedInterestCents)})'),
                selected: _waiveInterest,
                onSelected: (value) => _changeAbatement(() => _waiveInterest = value),
              ),
          ],
        ),
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Expanded(
            child: NumberField(
              key: const Key('credit-discount'),
              controller: _discount,
              decimal: true,
              inputFormatters: _moneyInput,
              decoration: InputDecoration(
                labelText: _discountInPercent ? 'Desconto (%)' : r'Desconto (R$)',
                suffixIcon: TextButton(
                  key: const Key('credit-discount-mode'),
                  onPressed: () => _changeAbatement(() {
                    _discountInPercent = !_discountInPercent;
                    _discount.clear();
                  }),
                  child: Text(_discountInPercent ? r'Usar R$' : 'Usar %'),
                ),
              ),
              onChanged: (_) => _changeAbatement(() {}),
              onSubmitted: (_) => _focusAmount(),
            ),
          ),
          Expanded(
            child: NumberField(
              key: const Key('credit-rounding'),
              controller: _rounding,
              decimal: true,
              inputFormatters: _moneyInput,
              decoration: const InputDecoration(labelText: r'Arredondar para (R$)'),
              onChanged: (_) => _changeAbatement(() {}, keepRounding: true),
              onSubmitted: (_) => _focusAmount(),
            ),
          ),
        ],
      ),
      if (whole > 0 && whole < typed.beforeRoundingCents && _rounding.text.isEmpty)
        Align(
          alignment: Alignment.centerRight,
          child: ActionChip(
            key: const Key('credit-rounding-suggested'),
            label: Text('Arredondar para ${formatCents(whole)}'),
            onPressed: () => _changeAbatement(() => _rounding.text = formatCents(whole).replaceFirst(r'R$ ', ''), keepRounding: true),
          ),
        ),
      if (plan.waivedFeeCents > 0) cut('credit-cut-fee', 'Multa retirada', plan.waivedFeeCents),
      if (plan.waivedInterestCents > 0) cut('credit-cut-interest', 'Juros retirados', plan.waivedInterestCents),
      if (plan.discountCents > 0) cut('credit-cut-discount', 'Desconto', plan.discountCents),
      if (plan.roundingCents > 0) cut('credit-cut-rounding', 'Arredondamento', plan.roundingCents),
      if (typed.error != null)
        Text(typed.error!, key: const Key('credit-abatement-error'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
      Text('Total a pagar: ${formatCents(plan.dueCents)}', key: const Key('credit-pay-due'), style: titles),
      if (needs.isNotEmpty)
        OutlinedButton.icon(
          key: const Key('credit-abatement-release'),
          icon: const Icon(Icons.lock_open, size: 18),
          label: const Text('Precisa de liberação: chamar o supervisor'),
          onPressed: _release,
        )
      else if (controller.creditAbatementNeeds(plan).isNotEmpty)
        Text(
          'Liberado por ${{for (final kind in controller.creditAbatementNeeds(plan)) _releases[kind]!.supervisorName}.join(', ')}.',
          key: const Key('credit-abatement-released'),
        ),
    ];
  }

  void _focusAmount() {
    _amountFocus.requestFocus();
    selectAllText(_amount);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final forms = _forms;
    final installments = {for (final pick in widget.picks) pick.installmentId}.length;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final dueCents = _dueCents;
        final change = controller.creditChangeCents(dueCents, _payments);
        final pix = _pixCharge();
        return PdvWindow(
        key: const Key('credit-payment-dialog'),
        size: PdvWindowSize.compact,
        title: 'Formas de pagamento',
        subtitle: '${widget.info.name} · $installments ${installments == 1 ? 'parcela marcada' : 'parcelas marcadas'}',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            _notice(context, controller),
            ..._abatements(context),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final form in forms)
                  ChoiceChip(
                    key: Key('credit-form-${form.id}'),
                    label: Text(form.name),
                    selected: _form?.id == form.id,
                    onSelected: (_) => setState(() => _pick(form)),
                  ),
                if (forms.isEmpty)
                  for (final entry in countedMethods.entries)
                    ChoiceChip(
                      key: Key('credit-method-${entry.key}'),
                      label: Text(entry.value),
                      selected: _method == entry.key,
                      onSelected: (_) => setState(() {
                        _form = null;
                        _method = entry.key;
                        _error = null;
                      }),
                    ),
              ],
            ),
            NumberField(
              key: const Key('credit-amount'),
              controller: _amount,
              focusNode: _amountFocus,
              decimal: true,
              inputFormatters: _moneyInput,
              decoration: const InputDecoration(
                labelText: 'Valor recebido (R\$)',
                helperText: 'Pagando menos, amortiza com o mesmo percentual em tudo.',
              ),
              onSubmitted: (_) => _add(),
            ),
            if (_card) TextField(
              controller: _brand,
              inputFormatters: [LengthLimitingTextInputFormatter(30)],
              decoration: const InputDecoration(labelText: 'Bandeira (opcional)'),
            ),
            if (_card || _form?.asksAuthorization == true)
              TextField(
                key: const Key('credit-authorization'),
                controller: _authorization,
                inputFormatters: [LengthLimitingTextInputFormatter(30)],
                decoration: InputDecoration(
                  labelText: _form?.asksAuthorization == true ? 'Autorização da maquininha' : 'Autorização da maquininha (opcional)',
                ),
                onSubmitted: (_) => _add(),
              ),
            if (pix != null)
              Column(
                children: [
                  QrCodeView(pix.code, key: const Key('credit-pix-qr'), size: 200),
                  Text('Pix de ${formatCents(pix.cents)} para ${pix.receiver}. Confira o comprovante antes de lançar.',
                      textAlign: TextAlign.center),
                ],
              ),
            if (_error != null)
              Text(_error!, key: const Key('credit-pay-error'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
            for (var i = 0; i < _payments.length; i += 1)
              Row(
                key: Key('credit-paid-$i'),
                children: [
                  Expanded(child: Text(_label(_payments[i]))),
                  Text(formatCents(_payments[i].amountCents)),
                  IconButton(
                    tooltip: 'Tirar esta forma',
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => setState(() {
                      _payments.removeAt(i);
                      _fillRemaining();
                    }),
                  ),
                ],
              ),
            Text(
              change == null
                  ? 'O lançado passa do total a pagar. Tire uma forma ou diminua o abatimento.'
                  : change > 0
                  ? 'Troco: ${formatCents(change)}'
                  : _paidCents == 0
                  ? 'Falta: ${formatCents(dueCents)}'
                  : 'Lançado: ${formatCents(_paidCents)} · falta ${formatCents(_remainingCents)}',
              key: const Key('credit-pay-status'),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ],
        ),
        actions: [
          const KeysHint(enter: 'lança a forma'),
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Voltar')),
          OutlinedButton(key: const Key('credit-pay-add'), onPressed: controller.busy ? null : _add, child: const Text('Lançar')),
          FilledButton(
            key: const Key('credit-confirm'),
            onPressed: controller.busy || _payments.isEmpty || change == null ? null : _receive,
            child: Text(_paidCents < dueCents ? 'Receber ${formatCents(_paidCents)}' : 'Receber'),
          ),
        ],
        );
      },
    );
  }
}

/// Como fica o crediário quando o cliente paga menos que o total: o percentual, o que continua em
/// aberto e o vencimento de cada parcela. Enter confirma.
class _AmortizationDialog extends StatelessWidget {
  const _AmortizationDialog({required this.info, required this.plan, required this.today});

  final CreditCustomerInfo info;
  final CreditReceiptPlan plan;
  final String today;

  static String _percent(int hundredths) => formatCents(hundredths).replaceFirst(r'R$ ', '');

  String _installment(CreditReceiptInstallment item) {
    final state = info.account.installments.where((state) => state.id == item.id).firstOrNull;
    final sale = info.account.sales[state?.saleId];
    return [
      if (state?.number != null) 'Parcela ${state!.number}${sale == null || sale.installmentCount == 0 ? '' : '/${sale.installmentCount}'}',
      if (sale != null && sale.code.isNotEmpty) sale.code,
      'vence ${brDay(item.dueDate)}',
    ].join(' · ');
  }

  String _due(CreditReceiptInstallment item) {
    if (item.newDueDate case final due?) return 'Novo vencimento: ${brDay(due)}';
    if (item.dueDate.compareTo(today) > 0) return 'O vencimento não muda.';
    return 'O vencimento não muda: o pagamento não chegou a ${_percent(info.account.policy.amortizationMinHundredths)}% da parcela.';
  }

  @override
  Widget build(BuildContext context) {
    final open = [for (final item in plan.installments) if (item.principalOpenAfterCents > 0) item];
    return PdvWindow(
      key: const Key('credit-amortization-dialog'),
      size: PdvWindowSize.compact,
      title: 'Amortizar o crediário?',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Text(
            'Pago: ${formatCents(plan.appliedCents)} de ${formatCents(plan.dueCents)} (${_percent(plan.appliedCents * 10000 ~/ plan.dueCents)}%)',
            key: const Key('credit-amortization-paid'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text(
            'Continua em aberto: ${formatCents(plan.dueCents - plan.appliedCents)}',
            key: const Key('credit-amortization-open'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          for (final item in open)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_installment(item), style: const TextStyle(fontWeight: FontWeight.w600)),
                Text(_due(item)),
              ],
            ),
        ],
      ),
      actions: [
        const KeysHint(enter: 'confirma'),
        TextButton(
          key: const Key('credit-amortization-back'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Voltar'),
        ),
        FilledButton(
          key: const Key('credit-amortization-confirm'),
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(true),
          child: Text('Receber ${formatCents(plan.appliedCents)}'),
        ),
      ],
    );
  }
}

/// Liberação da venda no crediário acima do limite do operador: outra pessoa com limite que cubra.
Future<({String supervisorId, String supervisorName, String reason})?> showCreditReleaseDialog(
  BuildContext context,
  PosController controller,
  int amountCents,
) {
  controller.clearNotice();
  return showDialog(context: context, routeSettings: const RouteSettings(name: 'liberacao-crediario'), builder: (_) => _CreditReleaseDialog(controller: controller, amountCents: amountCents));
}

class _CreditReleaseDialog extends StatefulWidget {
  const _CreditReleaseDialog({required this.controller, required this.amountCents});

  final PosController controller;
  final int amountCents;

  @override
  State<_CreditReleaseDialog> createState() => _CreditReleaseDialogState();
}

class _CreditReleaseDialogState extends State<_CreditReleaseDialog> {
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _reason = TextEditingController();
  final _pinFocus = FocusNode();

  @override
  void dispose() {
    for (final field in [_code, _pin, _reason]) {
      field.dispose();
    }
    _pinFocus.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final release = await widget.controller.releaseCredit(widget.amountCents, _code.text, _pin.text, _reason.text);
    if (release != null && mounted) Navigator.of(context).pop(release);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => PdvWindow(
      size: PdvWindowSize.compact,
      key: const Key('credit-release-dialog'),
      title: 'Liberar o crediário',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        // Folga entre os campos: o rótulo de cima não encosta no texto.
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _notice(context, widget.controller),
          Text(
            '${formatCents(widget.amountCents)} no crediário passa do seu limite. Outra pessoa com limite maior libera com o código e o PIN.',
          ),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('credit-release-code'),
                  controller: _code,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: const InputDecoration(labelText: 'Código de quem libera'),
                  onSubmitted: (_) => _pinFocus.requestFocus(),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  key: const Key('credit-release-pin'),
                  controller: _pin,
                  focusNode: _pinFocus,
                  obscureText: true,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                  decoration: const InputDecoration(labelText: 'PIN'),
                  onSubmitted: (_) => _confirm(),
                ),
              ),
            ],
          ),
          ReasonField(
            pos: widget.controller,
            place: 'credit.release',
            fieldKey: const Key('credit-release-reason'),
            controller: _reason,
            label: 'Motivo (opcional)',
          ),
          FaceApproveButton(
            controller: widget.controller,
            onApproved: (code) {
              _code.text = code;
              _pin.clear();
              _confirm();
            },
          ),
          RemoteReleaseButton(
            controller: widget.controller,
            // O limite de quem libera precisa cobrir o crediário todo da venda, não só esta parte.
            ask: () => (
              permission: 'sales.sell',
              description: releaseSummary('Crediário de ${formatCents(widget.amountCents)} acima do limite'),
              limitType: 'credit_sale',
              value: (widget.controller.creditInCartCents + widget.amountCents) / 100,
            ),
            onApproved: _confirm,
          ),
        ],
      ),
      actions: [
        const KeysHint(),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
        FilledButton(
          key: const Key('credit-release-confirm'),
          onPressed: widget.controller.busy ? null : _confirm,
          child: const Text('Liberar'),
        ),
      ],
    ),
  );
}
