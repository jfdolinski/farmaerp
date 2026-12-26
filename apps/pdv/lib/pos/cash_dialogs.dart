import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../face/face_widgets.dart';
import '../ui/caps.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import '../ui/keys_hint.dart';
import 'cash.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'reason_field.dart';
import 'remote_release.dart';

final _moneyInput = [FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')), LengthLimitingTextInputFormatter(13)];

Widget _dialogNotice(BuildContext context, PosController controller) {
  final notice = controller.notice;
  if (notice == null) return const SizedBox.shrink();
  return Container(
    key: const Key('cash-notice'),
    width: double.infinity,
    padding: const EdgeInsets.all(8),
    margin: const EdgeInsets.only(bottom: 8),
    color: Theme.of(context).colorScheme.errorContainer,
    child: Text('${notice.message} ${notice.action}'),
  );
}

/// Sangria (withdrawal) ou suprimento. Na sangria acima do limite, pede quem libere na mesma janela.
/// A sangria de devolução pede o documento da devolução: o valor vem dele e a devolução fica paga.
/// [returnCode] já abre a sangria de devolução com o documento (logo depois da devolução em dinheiro).
Future<void> showCashMovementDialog(BuildContext context, PosController controller, {required bool withdrawal, String? returnCode}) {
  controller.clearNotice();
  return showDialog<void>(
    context: context,
    routeSettings: RouteSettings(name: withdrawal ? 'sangria' : 'suprimento'),
    builder: (_) => _CashMovementDialog(controller: controller, withdrawal: withdrawal, returnCode: returnCode),
  );
}

class _CashMovementDialog extends StatefulWidget {
  const _CashMovementDialog({required this.controller, required this.withdrawal, this.returnCode});

  final PosController controller;
  final bool withdrawal;
  final String? returnCode;

  @override
  State<_CashMovementDialog> createState() => _CashMovementDialogState();
}

class _CashMovementDialogState extends State<_CashMovementDialog> {
  final _amount = TextEditingController();
  final _reason = TextEditingController();
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _amountFocus = FocusNode();
  final _reasonFocus = FocusNode();
  final _codeFocus = FocusNode();
  final _pinFocus = FocusNode();
  final _document = TextEditingController();
  final _documentFocus = FocusNode();
  bool _needsRelease = false;

  /// Sangria de devolução: o documento achado (id, código, total).
  bool _forReturn = false;
  Map<String, dynamic>? _refund;

  @override
  void initState() {
    super.initState();
    final code = widget.returnCode;
    if (code != null) {
      _forReturn = true;
      _document.text = code;
      WidgetsBinding.instance.addPostFrameCallback((_) => _findDocument());
    }
  }

  @override
  void dispose() {
    for (final field in [_amount, _reason, _code, _pin, _document]) {
      field.dispose();
    }
    for (final node in [_amountFocus, _reasonFocus, _codeFocus, _pinFocus, _documentFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  /// Acha o documento da devolução e preenche o valor e o motivo.
  Future<void> _findDocument() async {
    final found = await widget.controller.findReturnDocument(_document.text);
    if (!mounted) return;
    setState(() {
      _refund = found;
      if (found != null) {
        final cents = ((found['total'] as num) * 100).round();
        _amount.text = formatCents(cents).replaceFirst('R\$ ', '');
        _reason.text = 'Devolução ${found['code']} (venda ${found['sale_code']})';
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (found == null) {
        _documentFocus.requestFocus();
        selectAllText(_document);
      }
    });
  }

  /// Depois de um erro: o valor, o motivo, o código ou o PIN, o que estiver faltando.
  void _focusProblem() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final FocusNode node;
      if (_needsRelease) {
        node = _code.text.trim().isEmpty ? _codeFocus : _pinFocus;
      } else if ((parseCents(_amount.text) ?? 0) <= 0 || widget.controller.notice?.reference.contains('FA993') == true) {
        node = _amountFocus;
      } else {
        node = _reasonFocus;
      }
      node.requestFocus();
    });
  }

  Future<void> _confirm() async {
    final controller = widget.controller;
    if (_forReturn && _refund == null) return _findDocument();
    final cents = parseCents(_amount.text) ?? 0;
    final returnId = _forReturn ? _refund!['id'] as String : null;
    bool? done;
    if (!widget.withdrawal) {
      done = await controller.supply(cents, _reason.text);
    } else if (_needsRelease) {
      done = await controller.releaseWithdrawal(cents, _reason.text, _code.text, _pin.text, returnId: returnId);
      _pin.clear();
    } else {
      done = await controller.withdraw(cents, _reason.text, returnId: returnId);
      if (done == false) setState(() => _needsRelease = true);
    }
    if (done == true && mounted) {
      Navigator.of(context).pop();
    } else if (mounted) {
      _focusProblem();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final title = widget.withdrawal ? 'Sangria' : 'Suprimento';
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => PdvWindow(
        key: const Key('cash-movement-dialog'),
        title: title,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          // Folga entre os campos: o rótulo de cima não encosta no texto.
          spacing: 10,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _dialogNotice(context, controller),
            Text(widget.withdrawal
                ? 'Dinheiro que sai da gaveta (para o cofre ou o banco, ou para pagar uma devolução). Sai um comprovante para assinar.'
                : 'Troco que entra na gaveta. Sai um comprovante para assinar.'),
            if (widget.withdrawal)
              SegmentedButton<bool>(
                key: const Key('cash-kind'),
                segments: const [
                  ButtonSegment(value: false, label: Text('Sangria comum')),
                  ButtonSegment(value: true, label: Text('Devolução')),
                ],
                selected: {_forReturn},
                onSelectionChanged: _needsRelease
                    ? null
                    : (value) {
                        setState(() {
                          _forReturn = value.first;
                          _refund = null;
                          _amount.clear();
                          _reason.text = _forReturn ? '' : controller.database.standardReasonsFor('cash.withdrawal').preset ?? '';
                        });
                        WidgetsBinding.instance.addPostFrameCallback(
                          (_) => (_forReturn ? _documentFocus : _amountFocus).requestFocus(),
                        );
                      },
              ),
            if (_forReturn)
              TextField(
                key: const Key('cash-return-document'),
                controller: _document,
                focusNode: _documentFocus,
                autofocus: true,
                enabled: !_needsRelease,
                decoration: InputDecoration(
                  labelText: 'Documento da devolução (por exemplo D3-000012)',
                  helperText: _refund == null ? 'Leia ou digite o código do comprovante da devolução.' : null,
                ),
                onChanged: (_) => setState(() => _refund = null),
                onSubmitted: (_) => _findDocument(),
              ),
            NumberField(
              key: const Key('cash-amount'),
              controller: _amount,
              focusNode: _amountFocus,
              autofocus: !_forReturn,
              decimal: true,
              enabled: !_needsRelease && !_forReturn,
              onSubmitted: (_) => _reasonFocus.requestFocus(),
              inputFormatters: _moneyInput,
              decoration: const InputDecoration(labelText: 'Valor (R\$)'),
            ),
            ReasonField(
              pos: controller,
              place: widget.withdrawal ? 'cash.withdrawal' : 'cash.supply',
              fieldKey: const Key('cash-reason'),
              controller: _reason,
              focusNode: _reasonFocus,
              onSubmitted: (_) => _confirm(),
              enabled: !_needsRelease && !_forReturn,
              label: widget.withdrawal ? 'Motivo (por exemplo, envelope do cofre)' : 'Motivo',
            ),
            if (_needsRelease) ...[
              Text(
                'Esta sangria passa do seu limite. Um supervisor libera com o código e o PIN; acima do limite dele, o gerente.',
                key: const Key('cash-release-hint'),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('cash-release-code'),
                      controller: _code,
                      focusNode: _codeFocus,
                      autofocus: true,
                      onSubmitted: (_) => _pinFocus.requestFocus(),
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(labelText: 'Código de quem libera'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const Key('cash-release-pin'),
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
                ask: () {
                  final cents = parseCents(_amount.text) ?? 0;
                  if (cents <= 0) return null;
                  return (
                    permission: 'sales.sell',
                    description: releaseSummary('Sangria de ${formatCents(cents)}'),
                    limitType: 'cash_withdrawal',
                    value: cents / 100,
                  );
                },
                onApproved: _confirm,
              ),
            ],
          ],
        ),
        actions: [
          const KeysHint(),
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
          FilledButton(
            key: const Key('cash-confirm'),
            onPressed: controller.busy ? null : _confirm,
            child: Text(_needsRelease ? 'Liberar e registrar' : 'Registrar'),
          ),
        ],
      ),
    );
  }
}

/// Fechamento com conferência cega: o operador digita o que contou, sem ver o esperado.
Future<void> showCloseShiftDialog(BuildContext context, PosController controller) {
  controller.clearNotice();
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'fechar-caixa'), builder: (_) => _CloseShiftDialog(controller: controller));
}

class _CloseShiftDialog extends StatefulWidget {
  const _CloseShiftDialog({required this.controller});

  final PosController controller;

  @override
  State<_CloseShiftDialog> createState() => _CloseShiftDialogState();
}

class _CloseShiftDialogState extends State<_CloseShiftDialog> {
  final _fields = {for (final method in countedMethods.keys) method: TextEditingController()};
  final _note = TextEditingController();
  final _submitFocus = FocusNode();
  bool _confirming = false;

  /// Contagem por cédulas e moedas; mudou o dinheiro à mão, ela deixa de valer.
  Map<int, int>? _breakdown;

  List<ClosingMethod> get _methods => closingMethods(widget.controller.database.paymentForms);

  @override
  void dispose() {
    for (final field in [..._fields.values, _note]) {
      field.dispose();
    }
    _submitFocus.dispose();
    super.dispose();
  }

  /// Na conferência os campos travam: o foco vai para "Fechar o caixa", e o Enter fecha.
  void _review() {
    for (final field in _fields.values) {
      field.text = formatMoneyInput(field.text);
    }
    setState(() => _confirming = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _submitFocus.requestFocus();
    });
  }

  Future<void> _countCash() async {
    final counted = await showDialog<Map<int, int>>(context: context, routeSettings: const RouteSettings(name: 'contar-dinheiro'), builder: (_) => _CashCountDialog(initial: _breakdown ?? const {}));
    if (counted == null || !mounted) return;
    setState(() {
      _breakdown = counted;
      _fields['cash']!.text = formatCents(breakdownTotal(counted)).substring(3);
    });
  }

  Map<String, int?> get _counted => {for (final item in _methods) item.method: parseCents(formatMoneyInput(_fields[item.method]!.text))};

  Future<void> _close() async {
    final navigator = Navigator.of(context);
    final ok = await widget.controller.closeShift(_counted, note: _note.text, cashBreakdown: _breakdown);
    if (ok) navigator.pop();
  }

  Widget _methodField(ClosingMethod item) {
    final cash = item.method == 'cash';
    final field = NumberField(
      key: Key('count-${item.method}'),
      controller: _fields[item.method]!,
      autofocus: cash,
      decimal: true,
      money: true,
      enabled: !_confirming,
      inputFormatters: _moneyInput,
      decoration: InputDecoration(
        labelText: '${item.label} (R\$)',
        helperText: item.only == null ? null : 'Some só: ${item.only!.join(', ')}',
      ),
      onChanged: (_) => setState(() {
        if (cash) _breakdown = null;
      }),
    );
    if (!cash) return field;
    return Row(
      spacing: 12,
      children: [
        Expanded(child: field),
        OutlinedButton.icon(
          key: const Key('count-notes'),
          onPressed: _confirming ? null : _countCash,
          icon: const Icon(Icons.payments_outlined),
          label: const Text('Contar cédulas e moedas'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final methods = _methods;
        final counted = _counted;
        final cards = methods.length > 1;
        final missing = counted.values.any((value) => value == null);
        return PdvWindow(
          key: const Key('close-shift-dialog'),
          title: 'Fechar o caixa',
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              // Folga entre os campos: o rótulo de cima não encosta no texto.
              spacing: 10,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _dialogNotice(context, controller),
                Text(
                  'Conte o dinheiro da gaveta (com o fundo de troco)${cards ? ' e some os comprovantes das outras formas' : ''}. '
                  'Informe o que contou: a conferência com o sistema é feita pela gerência. Sem movimento, informe 0.',
                ),
                for (final item in methods) _methodField(item),
                TextField(
                  key: const Key('count-note'),
                  controller: _note,
                  enabled: !_confirming,
                  maxLength: 500,
                  decoration: const InputDecoration(labelText: 'Observação (opcional)'),
                ),
                if (_confirming)
                  Text(
                    'Confira antes de fechar: ${methods.map((e) => '${e.label} ${formatCents(counted[e.method] ?? 0)}').join(' · ')}. '
                    'Depois de fechado, o turno não reabre.',
                    key: const Key('close-shift-confirm-text'),
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
              ],
            ),
          ),
          actions: [
            const KeysHint(),
            TextButton(
              onPressed: () => _confirming ? setState(() => _confirming = false) : Navigator.of(context).pop(),
              child: Text(_confirming ? 'Corrigir' : 'Cancelar'),
            ),
            FilledButton(
              key: const Key('close-shift-submit'),
              focusNode: _submitFocus,
              onPressed: controller.busy || (!_confirming && missing)
                  ? null
                  : () => _confirming ? _close() : _review(),
              child: Text(_confirming ? 'Fechar o caixa' : 'Continuar'),
            ),
          ],
        );
      },
    );
  }
}

/// Contagem do dinheiro: a quantidade de cada moeda e cédula; o total vai para o campo Dinheiro.
class _CashCountDialog extends StatefulWidget {
  const _CashCountDialog({required this.initial});

  final Map<int, int> initial;

  @override
  State<_CashCountDialog> createState() => _CashCountDialogState();
}

class _CashCountDialogState extends State<_CashCountDialog> {
  late final _fields = {
    for (final cents in [...coinCents, ...noteCents]) cents: TextEditingController(text: widget.initial[cents]?.toString() ?? ''),
  };

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  Map<int, int> get _counted => {
    for (final MapEntry(key: cents, value: field) in _fields.entries)
      if (int.tryParse(field.text) case final quantity? when quantity > 0) cents: quantity,
  };

  Widget _column(String title, List<int> values, Map<int, int> counted) => Expanded(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
        for (final cents in values)
          Row(
            spacing: 12,
            children: [
              Expanded(
                child: NumberField(
                  key: Key('count-value-$cents'),
                  controller: _fields[cents]!,
                  autofocus: cents == coinCents.first,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(5)],
                  decoration: InputDecoration(labelText: 'Quantas de ${formatCents(cents)}'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              SizedBox(
                width: 120,
                child: Text(
                  counted[cents] == null ? '' : formatCents(cents * counted[cents]!),
                  textAlign: TextAlign.right,
                  style: const TextStyle(fontFeatures: tabularFigures),
                ),
              ),
            ],
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final counted = _counted;
    return PdvWindow(
      key: const Key('cash-count-dialog'),
      title: 'Contar cédulas e moedas',
      status: Text(
        'Total ${formatCents(breakdownTotal(counted))}',
        key: const Key('cash-count-total'),
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, fontFeatures: tabularFigures),
      ),
      content: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 32,
        children: [_column('Moedas', coinCents, counted), _column('Cédulas', noteCents, counted)],
      ),
      actions: [
        const KeysHint(),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
        FilledButton(
          key: const Key('cash-count-use'),
          onPressed: () => Navigator.of(context).pop(_counted),
          child: const Text('Usar este total'),
        ),
      ],
    );
  }
}
