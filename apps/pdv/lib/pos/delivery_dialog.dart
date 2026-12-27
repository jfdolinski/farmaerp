import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../core/server_clock.dart';
import '../customers/address_editor.dart';
import '../customers/contacts_dialog.dart' show addressLine, phoneLabels, phoneText;
import '../ui/caps.dart';
import '../ui/date_field.dart';
import '../ui/pdv_window.dart';
import 'cart.dart';
import 'flow_address.dart';
import 'money.dart';
import 'pos_auth.dart' show PosException;
import 'pos_controller.dart';

/// Entrega da venda (F5), em qualquer tela de venda: endereço (os do cliente ou um novo, pelo CEP),
/// quem recebe e o telefone, a forma (normal, expressa, agendada), a taxa calculada pelo Flow (sem
/// resposta em 60 s, digitada) e o pagamento: pago na loja ou pagar na entrega, com a forma combinada
/// e o troco para. A entrega sobe com a venda e a central manda ao Flow.
Future<void> showDeliveryDialog(BuildContext context, PosController controller) {
  if (!controller.canDeliver) return Future.value();
  controller.clearNotice();
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'entrega'), builder: (_) => _DeliveryDialog(controller: controller));
}

class _DeliveryDialog extends StatefulWidget {
  const _DeliveryDialog({required this.controller});

  final PosController controller;

  @override
  State<_DeliveryDialog> createState() => _DeliveryDialogState();
}

class _DeliveryDialogState extends State<_DeliveryDialog> {
  /// Endereço escolhido: 'current' (o da entrega já marcada), o id de um endereço do cliente ou 'new'.
  String _choice = 'new';
  final _address = AddressFields();
  bool _saveToCustomer = true;
  late final TextEditingController _contact;
  late final TextEditingController _phone;
  late final TextEditingController _note;
  /// Número da casa para o endereço do cliente que está sem ele (ou "S/N").
  final _number = TextEditingController();
  final _scheduled = TextEditingController();
  final _scheduledTime = TextEditingController();
  String _mode = 'normal';

  // Taxa: do Flow; sem resposta, digitada.
  int? _feeCents;
  String? _feeSource;
  bool _feeLoading = false;
  bool _feeManual = false;
  String? _feeMessage;
  final _feeText = TextEditingController();

  // Pagamento: na entrega (o padrão), com a forma combinada, ou já pago na loja.
  bool _onDelivery = true;
  final _amounts = {for (final method in deliveryMethods) method: TextEditingController()};
  final _changeFor = TextEditingController();
  bool _tried = false;
  bool _saving = false;
  String? _error;

  PosController get c => widget.controller;
  List<Map<String, Object?>> get _addresses => c.cart.customer == null ? const [] : c.customerContacts(c.cart.customer!.id).addresses;
  List<Map<String, Object?>> get _phones => c.cart.customer == null ? const [] : c.customerContacts(c.cart.customer!.id).phones;

  @override
  void initState() {
    super.initState();
    final current = c.cart.delivery;
    final customer = c.cart.customer;
    final phones = _phones;
    _contact = TextEditingController(text: current?.contactName ?? customer?.name ?? '');
    _phone = TextEditingController(text: current?.phone ?? (phones.isEmpty ? customer?.phone : phones.first['number'] as String?) ?? '');
    _note = TextEditingController(text: current?.note ?? '');
    if (current != null) {
      _choice = 'current';
      _address.reference.text = current.reference ?? '';
      _mode = current.mode;
      final when = current.scheduledFor?.toLocal();
      if (when != null) {
        String two(int v) => v.toString().padLeft(2, '0');
        _scheduled.text = '${two(when.day)}/${two(when.month)}/${when.year}';
        _scheduledTime.text = '${two(when.hour)}:${two(when.minute)}';
      }
      if (current.feeSource != null || current.feeCents > 0) {
        _feeCents = current.feeCents;
        _feeSource = current.feeSource ?? 'manual';
        _feeManual = _feeSource == 'manual';
        _feeText.text = formatCents(current.feeCents).replaceAll('R\$', '').trim();
      }
      _onDelivery = current.onDelivery;
      for (final p in current.planned) {
        _amounts[p.method]!.text = formatCents(p.cents).replaceAll('R\$', '').trim();
      }
      if (current.changeForCents != null) _changeFor.text = formatCents(current.changeForCents!).replaceAll('R\$', '').trim();
    } else {
      if (_addresses.isNotEmpty) _choice = _addresses.first['id']! as String;
      // Entrega nova: pagar na entrega, em dinheiro pelo total (acompanha a taxa).
      _fillSingleMethod();
    }
  }

  @override
  void dispose() {
    _address.dispose();
    for (final field in [_contact, _phone, _note, _number, _scheduled, _scheduledTime, _feeText, _changeFor, ..._amounts.values]) {
      field.dispose();
    }
    super.dispose();
  }

  /// Endereço do cliente escolhido (null: o atual ou um novo).
  Map<String, Object?>? get _chosen => _choice == 'new' || _choice == 'current' ? null : _addresses.firstWhere((a) => a['id'] == _choice);

  /// O endereço do cliente escolhido está sem número: pede na hora (ou "Sem número").
  bool get _asksNumber => _chosen != null && missingNumber(_chosen!['street_number'] as String?);

  /// O endereço em uma linha, como vai para o Flow (entrega e taxa): no formato que o mapa acha.
  String get _addressText {
    if (_choice == 'current') return c.cart.delivery?.address ?? '';
    final chosen = _chosen;
    if (chosen != null) {
      return flowAddressOf({...chosen, if (_asksNumber) 'street_number': _number.text.trim().isEmpty ? null : _number.text.trim()});
    }
    final data = _address.toJson(withLabel: false);
    return flowAddressLine(
      street: data['street'] as String?,
      number: data['streetNumber'] as String?,
      district: data['district'] as String?,
      city: data['city'] as String?,
      state: data['state'] as String?,
      postalCode: data['postalCode'] as String?,
    );
  }

  /// Para o entregador: o complemento na frente da referência.
  String? get _reference {
    if (_choice == 'current') return c.cart.delivery?.reference;
    final chosen = _chosen;
    if (chosen != null) return flowReference(chosen['complement'] as String?, chosen['reference'] as String?);
    return flowReference(_address.complement.text, _address.reference.text);
  }

  DateTime? get _when {
    final date = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$').firstMatch(_scheduled.text.trim());
    final time = RegExp(r'^(\d{2}):?(\d{2})$').firstMatch(_scheduledTime.text.trim());
    if (date == null || time == null) return null;
    final value = DateTime(int.parse(date[3]!), int.parse(date[2]!), int.parse(date[1]!), int.parse(time[1]!), int.parse(time[2]!));
    return value.isBefore(pdvNow()) || int.parse(time[1]!) > 23 || int.parse(time[2]!) > 59 ? null : value;
  }

  int get _totalCents => c.totalWithoutDeliveryFeeCents + (_feeCents ?? 0);

  List<({PaymentMethod method, int cents})> get _planned => [
    for (final entry in _amounts.entries)
      if ((parseCents(entry.value.text) ?? 0) > 0) (method: entry.key, cents: parseCents(entry.value.text)!),
  ];

  Map<String, String> get _errors {
    final planned = _planned;
    final cash = planned.where((p) => p.method == PaymentMethod.cash).fold(0, (sum, p) => sum + p.cents);
    final changeFor = parseCents(_changeFor.text);
    return {
      if (_choice == 'new') ..._address.errors(),
      if (_addressText.length < 5) 'address': 'Escolha ou informe o endereço',
      if (_asksNumber && _number.text.trim().isEmpty) 'number': 'Informe o número da casa (ou Sem número)',
      if (_contact.text.trim().isEmpty) 'contact': 'Informe quem recebe a entrega',
      if (_phone.text.trim().isNotEmpty && !RegExp(r'^\d{10,11}$').hasMatch(_phone.text.replaceAll(RegExp(r'\D'), '')))
        'phone': 'Telefone com DDD (10 ou 11 dígitos)',
      if (_mode == 'scheduled' && _when == null) 'scheduled': 'Data e hora da entrega (no futuro)',
      if (_feeCents == null) 'fee': _feeManual ? 'Digite a taxa (ou 0)' : 'Calcule a taxa no Flow',
      if (_onDelivery && planned.fold(0, (sum, p) => sum + p.cents) != _totalCents)
        'planned': 'A forma combinada precisa somar ${formatCents(_totalCents)}',
      if (_onDelivery && cash > 0 && changeFor != null && changeFor < cash) 'change': 'Troco para precisa cobrir o dinheiro',
    };
  }

  Future<void> _calculateFee() async {
    if (_addressText.length < 5) {
      setState(() => _tried = true);
      return;
    }
    setState(() {
      _feeLoading = true;
      _feeMessage = null;
    });
    final result = await c.quoteDeliveryFee(mode: _mode, address: _addressText, scheduledFor: _mode == 'scheduled' ? _when : null);
    if (!mounted) return;
    setState(() {
      _feeLoading = false;
      if (result.cents != null) {
        _feeCents = result.cents;
        _feeSource = 'flow';
        _feeManual = false;
        _feeText.text = formatCents(result.cents!).replaceAll('R\$', '').trim();
        _fillSingleMethod();
      } else {
        // Sem resposta do Flow (ou sem a ligação): a taxa é digitada.
        final display = ErrorDisplay.fromCode(result.code ?? 'FA684');
        _feeMessage = '${display.message} ${display.action}';
        _feeManual = true;
        _feeCents = parseCents(_feeText.text);
        _feeSource = 'manual';
        _fillSingleMethod();
      }
    });
  }

  /// Com uma forma só preenchida (ou nenhuma), ela acompanha o total.
  void _fillSingleMethod() {
    if (!_onDelivery) return;
    final filled = _amounts.entries.where((e) => e.value.text.trim().isNotEmpty).toList();
    final target = filled.length == 1 ? filled.first.value : (filled.isEmpty ? _amounts[PaymentMethod.cash] : null);
    target?.text = formatCents(_totalCents).replaceAll('R\$', '').trim();
  }

  Future<void> _save() async {
    setState(() {
      _tried = true;
      _error = null;
    });
    if (_errors.isNotEmpty) return;
    final digits = _phone.text.replaceAll(RegExp(r'\D'), '');
    final planned = _planned;
    final bool ok;
    try {
      ok = c.applyDelivery(SaleDelivery(
      address: _addressText,
      reference: _reference,
      contactName: _contact.text,
      phone: digits,
      note: _note.text,
      mode: _mode,
      scheduledFor: _mode == 'scheduled' ? _when : null,
      feeCents: _feeCents ?? 0,
      feeSource: _feeSource,
      onDelivery: _onDelivery,
      planned: _onDelivery ? planned : const [],
      changeForCents: _onDelivery && planned.any((p) => p.method == PaymentMethod.cash) ? parseCents(_changeFor.text) : null,
      ));
    } on Object catch (error) {
      // Nada falha calado: o motivo aparece no rodapé.
      final display = ErrorDisplay.fromCode(error is PosException ? error.code : 'FA000');
      setState(() => _error = '${display.message} ${display.action}');
      return;
    }
    if (!ok) {
      setState(() {});
      return;
    }
    // Endereço novo do cliente identificado: fica no cadastro (com internet; sem, a entrega segue).
    final customer = c.cart.customer;
    if (_choice == 'new' && _saveToCustomer && customer != null) {
      setState(() => _saving = true);
      String? code;
      try {
        code = await c.saveCustomerContact(customerId: customer.id, kind: 'address', data: _address.toJson());
      } on Object {
        code = 'FA984';
      }
      if (!mounted) return;
      setState(() => _saving = false);
      if (code != null) {
        final display = ErrorDisplay.fromCode(code);
        setState(() => _error = 'A entrega foi marcada, mas o endereço não ficou no cadastro: ${display.message} '
            'Feche com Voltar para seguir a venda.');
        return;
      }
    }
    if (!mounted) return;
    Navigator.pop(context);
    // Pedido separado: salvar a entrega já finaliza (pagar na entrega fecha; pago na loja vai ao pagamento).
    if (c.cart.locked) c.startPayment();
  }

  Widget _section(String title, List<Widget> children) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 8,
    children: [Text(title, style: Theme.of(context).textTheme.titleMedium), ...children],
  );

  @override
  Widget build(BuildContext context) {
    final notice = c.notice;
    // Pedido separado: o que veio preenchido do pedido fica travado; o resto pode mudar.
    final locked = c.cart.lockedDelivery;
    final errors = _tried ? _errors : const <String, String>{};
    Widget money(String key, String label, TextEditingController controller, {String? error, ValueChanged<String>? onChanged}) => TextField(
      key: Key(key),
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[\d,.]'))],
      decoration: InputDecoration(labelText: label, prefixText: 'R\$ ', errorText: error),
      onChanged: (value) {
        onChanged?.call(value);
        setState(() {});
      },
    );
    // O que falta para salvar (e os avisos) fica no rodapé, ao lado dos botões, sempre à vista.
    // "Escolha ou informe o endereço" sobra quando já diz o que falta no endereço novo.
    final missing = [
      for (final entry in errors.entries)
        if (entry.key != 'address' || errors.length == 1 || !errors.keys.any((k) => const {'postalCode', 'street', 'city', 'uf', 'cityCode'}.contains(k)))
          entry.value,
    ];
    final alert = notice == null && missing.isEmpty && _error == null
        ? null
        : Container(
            key: const Key('delivery-problems'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: Theme.of(context).colorScheme.errorContainer,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                if (notice != null) Text('${notice.message} ${notice.action}', key: const Key('delivery-notice')),
                if (missing.isNotEmpty)
                  Text('Para salvar a entrega: ${missing.join(' · ')}', key: const Key('delivery-missing'), maxLines: 2, overflow: TextOverflow.ellipsis),
                if (_error != null) Text(_error!, key: const Key('delivery-error')),
              ],
            ),
          );
    return PdvWindow(
      key: const Key('delivery-dialog'),
      title: 'Entrega',
      tags: ['Total com a taxa: ${formatCents(_totalCents)}'],
      status: alert,
      // Sem barra de rolagem: as partes lado a lado (três colunas; duas em tela estreita).
      content: LayoutBuilder(
              builder: (context, box) {
                final address = _section('Endereço', [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (c.cart.delivery != null)
                        ChoiceChip(
                          key: const Key('delivery-address-current'),
                          label: Text('Atual: ${c.cart.delivery!.address}'),
                          selected: _choice == 'current',
                          onSelected: (_) => setState(() => _choice = 'current'),
                        ),
                      if (!locked.contains('address'))
                      for (final a in _addresses)
                        ChoiceChip(
                          key: Key('delivery-address-${a['id']}'),
                          avatar: const Icon(Icons.home_outlined, size: 18),
                          label: Text('${addressLabels[a['label']] ?? 'Endereço'}: ${addressLine(a)}'),
                          selected: _choice == a['id'],
                          onSelected: (_) => setState(() => _choice = a['id']! as String),
                        ),
                      if (!locked.contains('address'))
                      ChoiceChip(
                        key: const Key('delivery-address-new'),
                        avatar: const Icon(Icons.add_location_alt_outlined, size: 18),
                        label: const Text('Novo endereço'),
                        selected: _choice == 'new',
                        onSelected: (_) => setState(() => _choice = 'new'),
                      ),
                    ],
                  ),
                  // Endereço do cliente sem número: o mapa do Flow precisa dele (ou "S/N").
                  if (_asksNumber)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 8,
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('delivery-number'),
                            controller: _number,
                            maxLength: 20,
                            decoration: const InputDecoration(labelText: 'Número da casa', counterText: ''),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                        OutlinedButton(
                          key: const Key('delivery-no-number'),
                          onPressed: () => setState(() => _number.text = 'S/N'),
                          child: const Text('Sem número'),
                        ),
                      ],
                    ),
                  if (_choice == 'new') ...[
                    AddressEditor(
                      fields: _address,
                      postal: c.postal,
                      // Os erros do endereço vão no rodapé (o que falta), sem crescer a coluna.
                      errors: const {},
                      keyPrefix: 'delivery-address',
                      onChanged: () => setState(() {}),
                    ),
                    if (c.cart.customer != null)
                      CheckboxListTile(
                        key: const Key('delivery-save-address'),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        value: _saveToCustomer,
                        onChanged: (value) => setState(() => _saveToCustomer = value ?? false),
                        title: const Text('Guardar o endereço no cadastro do cliente'),
                      ),
                  ],
                ]);
                final receiver = _section('Quem recebe', [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 10,
                    children: [
                      Expanded(
                        flex: 3,
                        child: TextField(
                          key: const Key('delivery-contact'),
                          controller: _contact,
                          enabled: !locked.contains('contact'),
                          maxLength: 120,
                          // O que falta fica no rodapé (sem crescer a coluna).
                          decoration: const InputDecoration(labelText: 'Nome', counterText: ''),
                          onChanged: (_) => setState(() {}),
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: TextField(
                          key: const Key('delivery-phone'),
                          controller: _phone,
                          enabled: !locked.contains('phone'),
                          keyboardType: TextInputType.phone,
                          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9() -]')), LengthLimitingTextInputFormatter(16)],
                          decoration: InputDecoration(labelText: 'Telefone com DDD', errorText: errors['phone']),
                          onChanged: (_) => setState(() {}),
                        ),
                      ),
                    ],
                  ),
                  if (_phones.length > 1 && !locked.contains('phone'))
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final p in _phones)
                          ActionChip(
                            key: Key('delivery-phone-${p['id']}'),
                            label: Text('${phoneLabels[p['label']] ?? ''} ${phoneText(p['number']! as String)}'),
                            onPressed: () => setState(() => _phone.text = p['number']! as String),
                          ),
                      ],
                    ),
                  TextField(
                    key: const Key('delivery-note'),
                    controller: _note,
                    enabled: !locked.contains('note'),
                    maxLength: 500,
                    decoration: const InputDecoration(labelText: 'Observação (portão, horário, interfone)', counterText: ''),
                  ),
                ]);
                final mode = _section('Forma da entrega', [
                  SegmentedButton<String>(
                    key: const Key('delivery-mode'),
                    segments: [for (final entry in deliveryModes.entries) ButtonSegment(value: entry.key, label: Text(entry.value))],
                    selected: {_mode},
                    onSelectionChanged: (value) => setState(() {
                      _mode = value.first;
                      // A taxa depende da forma: muda a forma, calcula de novo.
                      if (_feeSource == 'flow') _feeCents = null;
                    }),
                  ),
                  if (_mode == 'scheduled')
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 10,
                      children: [
                        Expanded(
                          child: DateField(
                            key: const Key('delivery-scheduled-date'),
                            controller: _scheduled,
                            label: 'Data',
                            firstDate: pdvNow(),
                            errorText: errors['scheduled'],
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                        Expanded(
                          child: TextField(
                            key: const Key('delivery-scheduled-time'),
                            controller: _scheduledTime,
                            keyboardType: TextInputType.datetime,
                            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[\d:]')), LengthLimitingTextInputFormatter(5)],
                            decoration: const InputDecoration(labelText: 'Hora (hh:mm)'),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                      ],
                    ),
                ]);
                final fee = _section('Taxa de entrega', [
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    runSpacing: 6,
                    children: [
                      FilledButton.icon(
                        key: const Key('delivery-fee-flow'),
                        onPressed: _feeLoading ? null : _calculateFee,
                        icon: const Icon(Icons.calculate_outlined),
                        label: Text(_feeLoading ? 'Consultando o Flow (até 60 s)...' : 'Calcular taxa no Flow'),
                      ),
                      if (_feeCents != null && _feeSource == 'flow')
                        Text('Taxa do Flow: ${formatCents(_feeCents!)}', key: const Key('delivery-fee-value')),
                    ],
                  ),
                  if (_feeMessage != null) Text(_feeMessage!, key: const Key('delivery-fee-message')),
                  if (_feeManual)
                    money('delivery-fee-manual', 'Taxa digitada', _feeText, error: errors['fee'], onChanged: (value) {
                      _feeCents = parseCents(value);
                      _feeSource = 'manual';
                      // A forma combinada acompanha o total com a taxa nova.
                      _fillSingleMethod();
                    }),
                  if (!_feeManual && errors['fee'] != null) Text(errors['fee']!, key: const Key('delivery-fee-error')),
                ]);
                Widget pair(PaymentMethod first, PaymentMethod second) => Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 10,
                  children: [
                    for (final method in [first, second])
                      Expanded(child: money('delivery-amount-${method.code}', method.label, _amounts[method]!)),
                  ],
                );
                final payment = _section('Pagamento', [
                  SegmentedButton<bool>(
                    key: const Key('delivery-payment'),
                    segments: const [
                      ButtonSegment(value: true, label: Text('Pagar na entrega')),
                      ButtonSegment(value: false, label: Text('Pago na loja')),
                    ],
                    selected: {_onDelivery},
                    onSelectionChanged: (value) => setState(() {
                      _onDelivery = value.first;
                      _fillSingleMethod();
                    }),
                  ),
                  if (_onDelivery) ...[
                    Text('Como o cliente vai pagar ao entregador (soma ${formatCents(_totalCents)}):'),
                    pair(deliveryMethods[0], deliveryMethods[1]),
                    pair(deliveryMethods[2], deliveryMethods[3]),
                    if (errors['planned'] != null) Text(errors['planned']!, key: const Key('delivery-planned-error')),
                    if (_planned.any((p) => p.method == PaymentMethod.cash))
                      money('delivery-change-for', 'Troco para', _changeFor, error: errors['change']),
                  ] else
                    const Text('O cliente já pagou no caixa: o entregador não cobra nada.'),
                ]);
                Widget column(List<Widget> parts) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 18, children: parts);
                final columns = box.maxWidth >= 1000
                    ? [(address, 5), (column([receiver, mode, fee]), 4), (payment, 4)]
                    : [(column([address, receiver]), 1), (column([mode, fee, payment]), 1)];
                return Row(
                  key: const Key('delivery-columns'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 28,
                  children: [for (final (child, flex) in columns) Expanded(flex: flex, child: child)],
                );
              },
            ),
      actions: [
        if (c.cart.delivery != null && !c.cart.locked)
          TextButton(
            key: const Key('delivery-remove'),
            onPressed: () {
              c.clearDelivery();
              Navigator.pop(context);
            },
            child: const Text('Tirar a entrega'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        FilledButton(
            key: const Key('delivery-save'),
            onPressed: _saving ? null : () => unawaited(_save()),
            child: Text(_saving ? 'Guardando o endereço...' : c.cart.locked ? 'Finalizar' : 'Salvar a entrega'),
          ),
      ],
    );
  }
}
