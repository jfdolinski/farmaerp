import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../ui/caps.dart';
import '../ui/date_field.dart';
import '../ui/pdv_window.dart';
import 'credit_engine.dart';
import 'credit_receipt.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart' show ReleaseDialog;

// Ações do crediário no recebimento (com internet): alterar o vencimento de uma parcela, reparcelar
// as parcelas marcadas e lançar um débito avulso. Cada uma tem a permissão dela; sem a permissão, um
// supervisor libera com código e PIN. A central grava e devolve o cliente atualizado.

final _moneyInput = [FilteringTextInputFormatter.allow(RegExp(r'[\d.,]')), LengthLimitingTextInputFormatter(13)];

/// Aviso quando só parte dos produtos de uma parcela está marcada.
const _wholeInstallment = 'Você marcou só alguns produtos, mas esta ação vale para a parcela inteira, com todos os produtos dela.';

/// AAAA-MM-DD de uma data digitada (dd/mm/aaaa); null quando não existe.
String? _isoDay(String text) {
  final day = parseBrDate(text);
  if (day == null) return null;
  return '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
}

/// Soma meses a AAAA-MM-DD; o dia que não existe no mês vira o último dia dele.
String addMonthsIso(String day, int months) {
  final parts = day.split('-').map(int.parse).toList();
  final total = parts[0] * 12 + (parts[1] - 1) + months;
  final year = total ~/ 12, month = total % 12 + 1;
  final last = DateTime.utc(year, month + 1, 0).day;
  final date = parts[2] > last ? last : parts[2];
  return '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${date.toString().padLeft(2, '0')}';
}

/// Parcelas novas do reparcelamento: o total dividido em [count], o centavo que sobra na primeira,
/// uma por mês a partir de [firstDue].
List<({String dueDate, int cents})> renegotiationPlan(int totalCents, int count, String firstDue) {
  final base = totalCents ~/ count;
  return [
    for (var i = 0; i < count; i += 1) (dueDate: addMonthsIso(firstDue, i), cents: base + (i == 0 ? totalCents - base * count : 0)),
  ];
}

/// Quem responde pela ação: null quem está no terminal tem a permissão; o id do supervisor que
/// liberou; ou falso (cancelou).
Future<({bool go, String? by})> _release(BuildContext context, PosController controller, String permission, String what) async {
  if (controller.can(permission)) return (go: true, by: null);
  String? released;
  await showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => ReleaseDialog(
      controller: controller,
      title: 'Liberar $what',
      message: '$what no crediário precisa de liberação.',
      needsSupervisor: true,
      confirmLabel: 'Liberar',
      onConfirm: (code, pin) async {
        released = (await controller.authorize(permission, code, pin))?.id;
        return released != null;
      },
    ),
  );
  return (go: released != null, by: released);
}

/// Janela comum das três ações: campos, erro (com o código do catálogo) e o botão de confirmar.
class _EditWindow extends StatelessWidget {
  const _EditWindow({
    required this.windowKey,
    required this.title,
    required this.children,
    required this.error,
    required this.confirmKey,
    required this.confirmLabel,
    required this.onConfirm,
    required this.busy,
    this.size = PdvWindowSize.compact,
  });

  final Key windowKey;
  final String title;
  final List<Widget> children;
  final String? error;
  final Key confirmKey;
  final String confirmLabel;
  final VoidCallback onConfirm;
  final bool busy;
  final PdvWindowSize size;

  @override
  Widget build(BuildContext context) => PdvWindow(
    key: windowKey,
    title: title,
    size: size,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        ...children,
        if (error != null)
          Text(error!, key: const Key('credit-edit-error'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancelar')),
      FilledButton(key: confirmKey, onPressed: busy ? null : onConfirm, child: Text(confirmLabel)),
    ],
  );
}

/// Base das três janelas: libera, chama a central e mostra o erro com o código.
abstract class _EditState<T extends StatefulWidget> extends State<T> {
  PosController get controller;
  String? error;
  bool busy = false;

  void fail(String code) {
    final display = ErrorDisplay.fromCode(code);
    setState(() => error = '${display.message} ${display.action} (${display.reference})');
  }

  Future<void> send(String customerId, String kind, Map<String, Object?> data, String what) async {
    final permission = PosController.creditActionPermissions[kind]!;
    final release = await _release(context, controller, permission, what);
    if (!mounted || !release.go) return;
    setState(() {
      busy = true;
      error = null;
    });
    final code = await controller.creditAction(customerId: customerId, kind: kind, data: data, authorizedBy: release.by);
    if (!mounted) return;
    setState(() => busy = false);
    if (code == null) {
      Navigator.of(context).pop(true);
    } else {
      fail(code);
    }
  }
}

/// Novo vencimento de uma parcela (a primeira marcada, ou escolhida na lista), com o motivo.
Future<bool> showCreditDueDateDialog(
  BuildContext context,
  PosController controller,
  CreditCustomerInfo info,
  Set<String> checked, {
  bool partial = false,
}) async =>
    await showDialog<bool>(
      context: context,
      routeSettings: const RouteSettings(name: 'vencimento-crediario'),
      builder: (_) => _DueDateDialog(controller: controller, info: info, checked: checked, partial: partial),
    ) ??
    false;

class _DueDateDialog extends StatefulWidget {
  const _DueDateDialog({required this.controller, required this.info, required this.checked, required this.partial});

  final bool partial;
  final PosController controller;
  final CreditCustomerInfo info;
  final Set<String> checked;

  @override
  State<_DueDateDialog> createState() => _DueDateDialogState();
}

class _DueDateDialogState extends _EditState<_DueDateDialog> {
  @override
  PosController get controller => widget.controller;
  late final List<InstallmentState> _open = [
    for (final state in widget.info.account.installments)
      if (!state.pending) state,
  ]..sort((a, b) => a.dueDate.compareTo(b.dueDate));
  String? _installmentId;
  final _due = TextEditingController();
  final _reason = TextEditingController();

  @override
  void initState() {
    super.initState();
    _installmentId = _open.where((state) => widget.checked.contains(state.id)).firstOrNull?.id ?? _open.firstOrNull?.id;
  }

  @override
  void dispose() {
    _due.dispose();
    _reason.dispose();
    super.dispose();
  }

  String _label(InstallmentState state) {
    final sale = widget.info.account.sales[state.saleId];
    final number = state.number == null ? '' : ' · parcela ${state.number}${sale == null ? '' : '/${sale.installmentCount}'}';
    return '${brDay(state.dueDate)} · ${sale?.code ?? 'Compra'}$number · ${formatCents(state.principalOpenCents)}';
  }

  void _confirm() {
    final day = _isoDay(_due.text);
    if (_installmentId == null) return fail('FA348');
    if (day == null || day.compareTo(controller.creditToday) < 0) return fail('FA349');
    if (_reason.text.trim().isEmpty) return fail('FA302');
    send(widget.info.id, 'due_date', {'installmentId': _installmentId, 'dueDate': day, 'reason': _reason.text.trim()}, 'Alterar vencimento');
  }

  @override
  Widget build(BuildContext context) => _EditWindow(
    windowKey: const Key('credit-due-dialog'),
    title: 'Alterar vencimento',
    error: error,
    busy: busy,
    confirmKey: const Key('credit-due-confirm'),
    confirmLabel: 'Salvar vencimento',
    onConfirm: _confirm,
    children: [
      DropdownButtonFormField<String>(
        key: const Key('credit-due-installment'),
        initialValue: _installmentId,
        isExpanded: true,
        decoration: const InputDecoration(labelText: 'Parcela'),
        items: [for (final state in _open) DropdownMenuItem(value: state.id, child: Text(_label(state)))],
        onChanged: (value) => setState(() => _installmentId = value),
      ),
      DateField(key: const Key('credit-due-date'), controller: _due, label: 'Novo vencimento'),
      TextField(
        key: const Key('credit-due-reason'),
        controller: _reason,
        maxLength: 500,
        decoration: const InputDecoration(labelText: 'Motivo'),
      ),
      const Text('Multa e juros passam a contar do novo vencimento.'),
      if (widget.partial) const Text(_wholeInstallment, key: Key('credit-whole-installment')),
    ],
  );
}

/// Reparcelamento das parcelas marcadas: soma o que devem hoje (com multa e juros), divide em parcelas
/// novas e mostra a prévia (vencimento e valor de cada uma, que dá para ajustar) antes de confirmar.
Future<bool> showCreditRenegotiationDialog(
  BuildContext context,
  PosController controller,
  CreditCustomerInfo info,
  Set<String> checked, {
  bool partial = false,
}) async =>
    await showDialog<bool>(
      context: context,
      routeSettings: const RouteSettings(name: 'reparcelamento'),
      builder: (_) => _RenegotiationDialog(controller: controller, info: info, checked: checked, partial: partial),
    ) ??
    false;

class _RenegotiationDialog extends StatefulWidget {
  const _RenegotiationDialog({required this.controller, required this.info, required this.checked, required this.partial});

  final bool partial;
  final PosController controller;
  final CreditCustomerInfo info;
  final Set<String> checked;

  @override
  State<_RenegotiationDialog> createState() => _RenegotiationDialogState();
}

class _RenegotiationDialogState extends _EditState<_RenegotiationDialog> {
  @override
  PosController get controller => widget.controller;
  late final List<InstallmentState> _chosen = [
    for (final state in widget.info.account.installments)
      if (!state.pending && widget.checked.contains(state.id)) state,
  ];
  late final int _originalCents = controller.creditSelectedCents(widget.info.account, {for (final state in _chosen) state.id});
  final _total = TextEditingController();
  final _count = TextEditingController(text: '1');
  final _first = TextEditingController();
  final _reason = TextEditingController();
  List<({TextEditingController due, TextEditingController amount})> _rows = [];

  @override
  void initState() {
    super.initState();
    _total.text = formatCents(_originalCents).replaceFirst(r'R$ ', '');
    _first.text = brDay(addMonthsIso(controller.creditToday, 1));
    _rebuild();
  }

  @override
  void dispose() {
    for (final row in _rows) {
      row.due.dispose();
      row.amount.dispose();
    }
    for (final field in [_total, _count, _first, _reason]) {
      field.dispose();
    }
    super.dispose();
  }

  /// Refaz a prévia pelo total, quantidade e primeiro vencimento.
  void _rebuild() {
    final total = parseCents(_total.text);
    final count = int.tryParse(_count.text.trim());
    final first = _isoDay(_first.text);
    if (total == null || total <= 0 || count == null || count < 1 || count > 24 || first == null) return;
    for (final row in _rows) {
      row.due.dispose();
      row.amount.dispose();
    }
    _rows = [
      for (final item in renegotiationPlan(total, count, first))
        (
          due: TextEditingController(text: brDay(item.dueDate)),
          amount: TextEditingController(text: formatCents(item.cents).replaceFirst(r'R$ ', '')),
        ),
    ];
  }

  int get _planCents => _rows.fold(0, (sum, row) => sum + (parseCents(row.amount.text) ?? 0));

  void _confirm() {
    if (_chosen.isEmpty) return fail('FA348');
    final installments = <Map<String, Object?>>[];
    String? previous;
    for (final row in _rows) {
      final day = _isoDay(row.due.text);
      final cents = parseCents(row.amount.text);
      if (day == null || cents == null || cents <= 0 || (previous != null && day.compareTo(previous) <= 0) || day.compareTo(controller.creditToday) < 0) {
        return fail('FA350');
      }
      previous = day;
      installments.add({'dueDate': day, 'amount': cents / 100});
    }
    if (installments.isEmpty) return fail('FA350');
    if (_reason.text.trim().isEmpty) return fail('FA302');
    send(widget.info.id, 'renegotiate', {
      'installmentIds': [for (final state in _chosen) state.id],
      'expectedTotal': _originalCents / 100,
      'installments': installments,
      'reason': _reason.text.trim(),
    }, 'Reparcelar');
  }

  @override
  Widget build(BuildContext context) {
    final plan = _planCents;
    final difference = plan - _originalCents;
    return _EditWindow(
      windowKey: const Key('credit-renegotiate-dialog'),
      title: 'Reparcelar',
      size: PdvWindowSize.large,
      error: error,
      busy: busy,
      confirmKey: const Key('credit-renegotiate-confirm'),
      confirmLabel: 'Reparcelar',
      onConfirm: _confirm,
      children: [
        Text(
          '${_chosen.length} ${_chosen.length == 1 ? 'parcela marcada' : 'parcelas marcadas'}: '
          '${formatCents(_originalCents)} hoje, com multa e juros. Elas ficam como reparceladas.',
          key: const Key('credit-renegotiate-original'),
        ),
        if (widget.partial) const Text(_wholeInstallment, key: Key('credit-whole-installment')),
        Row(
          spacing: 10,
          children: [
            Expanded(
              child: TextField(
                key: const Key('credit-renegotiate-total'),
                controller: _total,
                inputFormatters: _moneyInput,
                decoration: const InputDecoration(labelText: 'Total reparcelado (R\$)'),
                onChanged: (_) => setState(_rebuild),
              ),
            ),
            Expanded(
              child: TextField(
                key: const Key('credit-renegotiate-count'),
                controller: _count,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(2)],
                decoration: const InputDecoration(labelText: 'Parcelas (até 24)'),
                onChanged: (_) => setState(_rebuild),
              ),
            ),
            Expanded(
              child: DateField(
                key: const Key('credit-renegotiate-first'),
                controller: _first,
                label: 'Primeiro vencimento',
                onChanged: (_) => setState(_rebuild),
              ),
            ),
          ],
        ),
        const Text('Parcelas novas (dá para ajustar o vencimento e o valor de cada uma):'),
        for (var i = 0; i < _rows.length; i += 1)
          Row(
            key: Key('credit-renegotiate-row-$i'),
            spacing: 10,
            children: [
              SizedBox(width: 90, child: Text('${i + 1} de ${_rows.length}')),
              Expanded(child: DateField(key: Key('credit-renegotiate-due-$i'), controller: _rows[i].due, label: 'Vencimento')),
              Expanded(
                child: TextField(
                  key: Key('credit-renegotiate-amount-$i'),
                  controller: _rows[i].amount,
                  inputFormatters: _moneyInput,
                  decoration: const InputDecoration(labelText: 'Valor (R\$)'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
          ),
        Text(
          'Soma das parcelas novas: ${formatCents(plan)}'
          '${difference == 0 ? '' : ' (${difference > 0 ? 'acima' : 'abaixo'} do total de hoje em ${formatCents(difference.abs())})'}',
          key: const Key('credit-renegotiate-sum'),
        ),
        TextField(
          key: const Key('credit-renegotiate-reason'),
          controller: _reason,
          maxLength: 500,
          decoration: const InputDecoration(labelText: 'Motivo'),
        ),
      ],
    );
  }
}

/// Débito avulso na conta do cliente: valor, vencimento e motivo; vira uma parcela nova.
Future<bool> showCreditDebitDialog(BuildContext context, PosController controller, CreditCustomerInfo info) async =>
    await showDialog<bool>(
      context: context,
      routeSettings: const RouteSettings(name: 'debito-avulso'),
      builder: (_) => _DebitDialog(controller: controller, info: info),
    ) ??
    false;

class _DebitDialog extends StatefulWidget {
  const _DebitDialog({required this.controller, required this.info});

  final PosController controller;
  final CreditCustomerInfo info;

  @override
  State<_DebitDialog> createState() => _DebitDialogState();
}

class _DebitDialogState extends _EditState<_DebitDialog> {
  @override
  PosController get controller => widget.controller;
  final _amount = TextEditingController();
  late final _due = TextEditingController(text: brDay(addMonthsIso(widget.controller.creditToday, 1)));
  final _reason = TextEditingController();

  @override
  void dispose() {
    _amount.dispose();
    _due.dispose();
    _reason.dispose();
    super.dispose();
  }

  void _confirm() {
    final cents = parseCents(_amount.text);
    final day = _isoDay(_due.text);
    if (cents == null || cents <= 0) return fail('FA351');
    if (day == null || day.compareTo(controller.creditToday) < 0) return fail('FA349');
    if (_reason.text.trim().isEmpty) return fail('FA302');
    send(widget.info.id, 'debit', {'amount': cents / 100, 'dueDate': day, 'reason': _reason.text.trim()}, 'Lançar débito');
  }

  @override
  Widget build(BuildContext context) => _EditWindow(
    windowKey: const Key('credit-debit-dialog'),
    title: 'Lançar débito',
    error: error,
    busy: busy,
    confirmKey: const Key('credit-debit-confirm'),
    confirmLabel: 'Lançar débito',
    onConfirm: _confirm,
    children: [
      TextField(
        key: const Key('credit-debit-amount'),
        controller: _amount,
        autofocus: true,
        inputFormatters: _moneyInput,
        decoration: const InputDecoration(labelText: 'Valor (R\$)'),
      ),
      DateField(key: const Key('credit-debit-due'), controller: _due, label: 'Vencimento'),
      TextField(
        key: const Key('credit-debit-reason'),
        controller: _reason,
        maxLength: 500,
        decoration: const InputDecoration(labelText: 'Motivo'),
      ),
      const Text('Vira uma parcela nova no crediário do cliente, recebida no caixa como as outras.'),
    ],
  );
}
