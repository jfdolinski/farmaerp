import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../face/face_widgets.dart';
import '../local/local_database.dart' show LocalPaymentForm;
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
import 'remote_release.dart';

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
/// as contas a receber por produto, em ordem de vencimento; o operador marca as parcelas e aperta F10
/// para as formas de pagamento. Sai o comprovante.
Future<void> showCreditReceiptDialog(BuildContext context, PosController controller) {
  controller.clearNotice();
  return showDialog<void>(context: context, builder: (_) => _CreditReceiptDialog(controller: controller));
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

  /// Parcelas desmarcadas (pelo id da parcela): todas vêm marcadas; as novas (reparcelamento,
  /// débito) também.
  final _unchecked = <String>{};
  String? _error;

  /// O que a tela mostra do cliente, montado uma vez por versão do cliente (o controller devolve o
  /// mesmo objeto enquanto nada muda) e por dia: redesenhar não recalcula as parcelas.
  ({CreditCustomerInfo info, String today, CreditSummary summary, List<CreditReceiptLine> lines})? _view;

  ({CreditCustomerInfo info, String today, CreditSummary summary, List<CreditReceiptLine> lines}) _viewOf(CreditCustomerInfo info, String today) {
    final view = _view;
    if (view != null && identical(view.info, info) && view.today == today) return view;
    return _view = (info: info, today: today, summary: info.account.summary(today), lines: creditReceiptLines(info.account, today));
  }

  /// Parcelas marcadas: as que podem ser recebidas e não foram desmarcadas.
  Set<String> get _checked {
    final lines = _view?.lines ?? const <CreditReceiptLine>[];
    return {
      for (final line in lines)
        if (!line.state.pending && !_unchecked.contains(line.installmentId)) line.installmentId,
    };
  }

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

  void _choose(String customerId) {
    setState(() {
      _customerId = customerId;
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
    final done = await showCreditPaymentDialog(context, widget.controller, info, checked);
    if (done && mounted) Navigator.of(context).pop();
  }

  Widget _customerList(PosController controller) {
    final today = controller.creditToday;
    final customers = controller.creditReceiptCustomers(_search.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        TextField(
          key: const Key('credit-search'),
          controller: _search,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Cliente (nome ou código)'),
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) {
            if (customers.length == 1) _choose(customers.single.id);
          },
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
            onSelect: (row) => _choose(customers[row].id),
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
        value: formatCents(controller.creditSelectedCents(info.account, checked)),
        detail: count(checked.length),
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
    void toggle(String id) => setState(() {
      if (!_unchecked.remove(id)) _unchecked.add(id);
      _error = null;
    });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _notice(context, controller),
        PdvFigureGrid(
          children: [
            for (var i = 0; i < figures.length; i += 1) PdvAppear(delay: PdvMotion.stagger * i, child: figures[i]),
          ],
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
                if (checked.contains(lines[i].installmentId)) i,
            },
            checkEnabled: (row) => !lines[row].state.pending,
            checkKeys: [for (var i = 0; i < lines.length; i += 1) Key('credit-check-$i')],
            onCheck: (row) => toggle(lines[row].installmentId),
            onCheckAll: _checkAll,
          ),
        ),
      ],
    );
  }

  /// Marca todas (as que podem ser recebidas) ou desmarca todas.
  void _checkAll(bool all) => setState(() {
    _error = null;
    _unchecked.clear();
    if (!all) _unchecked.addAll([for (final line in _view?.lines ?? const <CreditReceiptLine>[]) line.installmentId]);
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
                    onPressed: controller.busy ? null : () async => _edited(await showCreditDueDateDialog(context, controller, info, _checked)),
                    child: const Text('Alterar vencimento'),
                  ),
                  TextButton(
                    key: const Key('credit-renegotiate'),
                    onPressed: controller.busy || _checked.isEmpty
                        ? null
                        : () async => _edited(await showCreditRenegotiationDialog(context, controller, info, _checked)),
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
/// cartão com bandeira e autorização, Pix com QR Code). Lançado o que cobre as parcelas marcadas,
/// recebe na hora; com menos, o botão Receber abate o que foi pago. Devolve verdadeiro se recebeu.
Future<bool> showCreditPaymentDialog(
  BuildContext context,
  PosController controller,
  CreditCustomerInfo info,
  Set<String> installmentIds,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (_) => _CreditPaymentDialog(controller: controller, info: info, installmentIds: installmentIds),
    ) ??
    false;

class _CreditPaymentDialog extends StatefulWidget {
  const _CreditPaymentDialog({required this.controller, required this.info, required this.installmentIds});

  final PosController controller;
  final CreditCustomerInfo info;
  final Set<String> installmentIds;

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

  /// Formas cadastradas que valem no recebimento (dinheiro, cartões e Pix).
  List<LocalPaymentForm> get _forms => [
    for (final form in widget.controller.paymentForms)
      if (countedMethods.containsKey(form.kind)) form,
  ];

  int get _dueCents => widget.controller.creditSelectedCents(widget.info.account, widget.installmentIds);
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

  Future<void> _receive() async {
    if (_payments.isEmpty) {
      await _add();
      return;
    }
    final done = await widget.controller.receiveCreditPayments(
      customerId: widget.info.id,
      payments: [..._payments],
      installmentIds: widget.installmentIds,
    );
    if (!mounted) return;
    if (done) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {});
    }
  }

  String _label(CreditReceiptPayment payment) => countedMethods[payment.method] ?? payment.method;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final forms = _forms;
    final change = controller.creditChangeCents(_dueCents, _payments) ?? 0;
    final pix = _pixCharge();
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => PdvWindow(
        key: const Key('credit-payment-dialog'),
        size: PdvWindowSize.compact,
        title: 'Formas de pagamento',
        subtitle: '${widget.info.name} · ${widget.installmentIds.length} '
            '${widget.installmentIds.length == 1 ? 'parcela marcada' : 'parcelas marcadas'}',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            _notice(context, controller),
            Text('Selecionado: ${formatCents(_dueCents)}', key: const Key('credit-pay-due'), style: Theme.of(context).textTheme.titleMedium),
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
                helperText: 'Abate primeiro multa e juros, depois as parcelas marcadas, da mais antiga.',
              ),
              onSubmitted: (_) => _add(),
            ),
            if (_card) TextField(controller: _brand, decoration: const InputDecoration(labelText: 'Bandeira (opcional)')),
            if (_card || _form?.asksAuthorization == true)
              TextField(
                key: const Key('credit-authorization'),
                controller: _authorization,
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
              change > 0
                  ? 'Troco: ${formatCents(change)}'
                  : _paidCents == 0
                  ? 'Falta: ${formatCents(_dueCents)}'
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
            onPressed: controller.busy || _payments.isEmpty ? null : _receive,
            child: Text(_paidCents < _dueCents ? 'Receber ${formatCents(_paidCents)}' : 'Receber'),
          ),
        ],
      ),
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
  return showDialog(context: context, builder: (_) => _CreditReleaseDialog(controller: controller, amountCents: amountCents));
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
          TextField(
            key: const Key('credit-release-reason'),
            controller: _reason,
            maxLength: 500,
            decoration: const InputDecoration(labelText: 'Motivo (opcional)'),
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
