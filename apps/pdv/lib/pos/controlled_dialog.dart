import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../face/face_widgets.dart';
import '../ui/caps.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import '../ui/keys_hint.dart';
import '../ui/date_field.dart';
import 'controlled.dart';
import 'controlled_mark.dart';
import 'focus_kit.dart';
import '../local/local_database.dart' show LocalProfessional, LocalUser;
import 'cart.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart' show changeSaleItem, showRegistrationRelease;
import 'reason_field.dart';

/// Ao finalizar, um controlado da venda sem receita: preencher, voltar aos itens ou tirar da venda.
class ControlledPanel extends StatelessWidget {
  const ControlledPanel({super.key, required this.controller, required this.pending, this.focusNode});

  final PosController controller;
  final PendingControlled pending;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      key: const Key('controlled-panel'),
      color: colors.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Antes de receber: ${pending.product.name} é controlado (lista ${pending.product.controlledClass}).',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            Text(pending.suggestedType.requiresBuyer
                ? 'A venda precisa da ${pending.suggestedType.label.toLowerCase()}, dos dados do comprador e da liberação do farmacêutico.'
                : 'A venda precisa da ${pending.suggestedType.label.toLowerCase()}, da idade e do sexo do paciente e da liberação do farmacêutico.'),
            if (controller.controlledWithoutRelease.length > 1)
              Text('Controlados sem receita nesta venda: ${controller.controlledWithoutRelease.length}.'),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(key: const Key('controlled-back'), onPressed: controller.cancelControlled, child: const Text('Voltar aos itens')),
                TextButton(key: const Key('controlled-cancel'), onPressed: () => changeSaleItem(
                  context,
                  controller,
                  pending.line,
                  ItemChange.remove,
                  apply: (releasedBy, _) => controller.dropControlled(releasedBy: releasedBy),
                ), child: const Text('Não vender')),
                FilledButton(
                  key: const Key('controlled-open'),
                  focusNode: focusNode,
                  onPressed: () => showControlledDialog(context, controller),
                  child: const Text('Preencher a receita'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> showControlledDialog(BuildContext context, PosController controller) {
  final pending = controller.pendingControlled;
  if (pending == null) return Future.value();
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'receita'), builder: (_) => _ControlledDialog(controller: controller, pending: pending));
}

class _ControlledDialog extends StatefulWidget {
  const _ControlledDialog({required this.controller, required this.pending});

  final PosController controller;
  final PendingControlled pending;

  @override
  State<_ControlledDialog> createState() => _ControlledDialogState();
}

class _ControlledDialogState extends State<_ControlledDialog> {
  late final PrescriptionForm _form = PrescriptionForm(type: widget.pending.suggestedType);
  late final List<ControlledBatch> _batches = widget.controller.controlledBatches(widget.pending.product);
  late final _quantity = TextEditingController(text: '${(widget.pending.quantityMilli / 1000).ceil()}');
  final _fields = <String, TextEditingController>{};
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _reason = TextEditingController();
  bool _tried = false;

  /// Primeiro a receita (0), depois os lotes (1).
  int _step = 0;

  /// Quantidade de cada lote, em unidades, pelo id do lote.
  final _batchQuantities = <String, TextEditingController>{};

  /// Cadastro do cliente da venda (null sem cliente): preenche o comprador e, se pedir, o paciente.
  late final Map<String, Object?>? _customer = widget.controller.saleCustomerData;
  String? _customerMessage;

  @override
  void initState() {
    super.initState();
    _suggest();
    final customer = _customer;
    if (customer != null) {
      fillBuyerFromCustomer(_form, customer);
      _field('buyerName').text = _form.buyerName;
      _field('buyerDocument').text = _form.buyerDocument;
      _field('buyerIssuer').text = _form.buyerIssuer;
      _field('buyerState').text = _form.buyerState;
      _customerMessage = 'Comprador preenchido com o cliente da venda. Confira com o documento.';
    }
    // UF já vem com a da filial (dá para trocar).
    final branchState = widget.controller.branchState;
    if (branchState != null) {
      if (_form.prescriberState.isEmpty) _field('prescriberState').text = _form.prescriberState = branchState;
      if (_form.buyerState.isEmpty) _field('buyerState').text = _form.buyerState = branchState;
    }
    _focusProblem();
  }

  TextEditingController _batchField(String id) => _batchQuantities.putIfAbsent(id, TextEditingController.new);

  /// Divisão sugerida: o lote lido no código de barras e depois o que vence antes.
  void _suggest() {
    final suggested = suggestBatches(_batches, _quantityMilli, preferredId: widget.pending.line.batchId);
    for (final batch in _batches) {
      final quantity = suggested.where((item) => item.batch.id == batch.id).firstOrNull?.quantityMilli ?? 0;
      _batchField(batch.id).text = quantity == 0 ? '' : '${quantity ~/ 1000}';
    }
  }

  /// Lotes com quantidade digitada, na ordem da tela.
  List<BatchAllocation> get _allocations => [
    for (final batch in _batches)
      if ((int.tryParse(_batchField(batch.id).text) ?? 0) > 0)
        (batch: batch, quantityMilli: int.parse(_batchField(batch.id).text) * 1000),
  ];

  int get _allocatedMilli => _allocations.fold(0, (sum, item) => sum + item.quantityMilli);

  /// Paciente é o cliente da venda: nome e idade pela data de nascimento (o sexo não está no cadastro).
  void _patientFromCustomer() {
    final customer = _customer;
    if (customer == null) return;
    setState(() {
      _field('patientName').text = (customer['name'] as String?) ?? '';
      final age = ageOn(customer['birth_date'] as String?, widget.controller.now);
      if (age != null) _field('patientAge').text = '$age';
      _collect();
    });
    _focusProblem();
  }

  /// Confere a receita e passa para os lotes.
  void _toBatches() {
    _collect();
    setState(() => _tried = true);
    if (prescriptionErrors(_form, widget.controller.now).isNotEmpty) {
      _focusProblem();
      return;
    }
    setState(() => _step = 1);
    _focusProblem();
  }

  @override
  void dispose() {
    for (final field in [..._fields.values, ..._batchQuantities.values, _quantity, _code, _pin, _reason, _prescriberSearch]) {
      field.dispose();
    }
    for (final node in [..._focuses.values, _reasonFocus, _codeFocus, _pinFocus, _releaseFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  TextEditingController _field(String name) => _fields.putIfAbsent(name, TextEditingController.new);

  String? _reuseMessage;
  final _prescriberSearch = TextEditingController();
  List<LocalProfessional> _prescribers = const [];
  late final List<LocalProfessional> _customerPrescribers = widget.controller.customerPrescribers();
  String? _prescriberMessage;

  /// Preenche o prescritor com um do cadastro.
  void _choosePrescriber(LocalProfessional professional) {
    setState(() {
      _form
        ..prescriberName = professional.name
        ..prescriberCouncil = professional.council
        ..prescriberNumber = professional.registration
        ..prescriberState = professional.state;
      _field('prescriberName').text = professional.name;
      _field('prescriberNumber').text = professional.registration;
      _field('prescriberState').text = professional.state;
      _prescribers = const [];
      _prescriberSearch.clear();
      _prescriberMessage = null;
      _formVersion += 1;
    });
    _focusProblem();
  }

  /// Supervisor que liberou o cadastro (quem está no terminal não tem "Cadastrar prescritor no PDV").
  String? _prescriberAuthorizedBy;

  Future<void> _registerPrescriber() async {
    _collect();
    if (!widget.controller.can('pdv.prescriber_create') && _prescriberAuthorizedBy == null) {
      final released = await showRegistrationRelease(context, widget.controller, permission: 'pdv.prescriber_create', what: 'prescritor');
      if (!mounted || released == null) return;
      _prescriberAuthorizedBy = released;
    }
    final saved = widget.controller.registerPrescriber(_form, authorizedBy: _prescriberAuthorizedBy);
    setState(() {
      _tried = true;
      _prescriberMessage = saved == null ? null : 'Prescritor cadastrado: ${saved.label}.';
    });
  }

  /// Muda quando a receita é trazida de outro item, para os campos de escolha mostrarem o valor novo.
  int _formVersion = 0;

  String _dateText(DateTime? value) => value == null
      ? ''
      : '${value.day.toString().padLeft(2, '0')}/${value.month.toString().padLeft(2, '0')}/${value.year}';

  /// Traz a receita de outro item da venda. Só com o mesmo tipo de receita.
  void _reuse(CartLine source) {
    final copy = reusePrescription(source.controlled!.form!, _form.type);
    setState(() {
      if (copy == null) {
        _reuseMessage = 'A receita de ${source.product.name} é ${source.controlled!.form!.type.label}; '
            'este item pede ${_form.type.label}.';
        return;
      }
      _form
        ..number = copy.number
        ..date = copy.date
        ..prescriberName = copy.prescriberName
        ..prescriberCouncil = copy.prescriberCouncil
        ..prescriberNumber = copy.prescriberNumber
        ..prescriberState = copy.prescriberState
        ..buyerName = copy.buyerName
        ..buyerDocumentType = copy.buyerDocumentType
        ..buyerDocument = copy.buyerDocument
        ..buyerIssuer = copy.buyerIssuer
        ..buyerState = copy.buyerState
        ..patientName = copy.patientName
        ..patientAge = copy.patientAge
        ..patientSex = copy.patientSex;
      final values = {
        'number': copy.number, 'date': _dateText(copy.date), 'prescriberName': copy.prescriberName,
        'prescriberNumber': copy.prescriberNumber, 'prescriberState': copy.prescriberState, 'buyerName': copy.buyerName,
        'buyerDocument': copy.buyerDocument, 'buyerIssuer': copy.buyerIssuer, 'buyerState': copy.buyerState,
        'patientName': copy.patientName, 'patientAge': copy.patientAge?.toString() ?? '',
      };
      values.forEach((name, value) => _field(name).text = value);
      _reuseMessage = _form.type.isNotification
          ? 'Dados trazidos de ${source.product.name}. A notificação vale para um só medicamento: informe o número e a data desta.'
          : 'Receita trazida de ${source.product.name}. Confira e siga para os lotes.';
      _formVersion += 1;
    });
    _focusProblem();
  }

  int get _quantityMilli => (int.tryParse(_quantity.text) ?? 0) * 1000;

  /// Sem saldo para a quantidade, somando todos os lotes: só a liberação pendente.
  bool get _pendingOnly => _batches.fold(0, (sum, batch) => sum + batch.availableMilli) < _quantityMilli;

  DateTime? _date(String text) {
    final match = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$').firstMatch(text.trim());
    if (match == null) return null;
    final day = int.parse(match[1]!), month = int.parse(match[2]!), year = int.parse(match[3]!);
    final value = DateTime(year, month, day);
    return value.day == day && value.month == month ? value : null;
  }

  void _collect() {
    _form
      ..number = _field('number').text
      ..date = _date(_field('date').text)
      ..prescriberName = _field('prescriberName').text
      ..prescriberNumber = _field('prescriberNumber').text
      ..prescriberState = _field('prescriberState').text.trim().toUpperCase()
      ..buyerName = _field('buyerName').text
      ..buyerDocument = _field('buyerDocument').text
      ..buyerIssuer = _field('buyerIssuer').text
      ..buyerState = _field('buyerState').text.trim().toUpperCase()
      ..patientName = _field('patientName').text
      ..patientAge = int.tryParse(_field('patientAge').text);
  }

  /// Faltando campo obrigatório (sem contar receita vencida, que não sai nem com o farmacêutico).
  Map<String, String> get _errors => prescriptionErrors(_form, widget.controller.now);
  bool get _incomplete => _errors.isNotEmpty;

  /// Quem liberou vender menos do que estava na venda, e até que quantidade.
  ({LocalUser user, int quantityMilli})? _reduced;

  /// Receita com menos do que estava na venda conta como diminuir o item: sem a permissão, pede o
  /// supervisor (uma vez para a mesma quantidade ou mais). Devolve false quando não liberaram.
  Future<bool> _askReduction(int quantityMilli) async {
    final line = widget.pending.line;
    if (quantityMilli <= 0 || quantityMilli >= line.quantityMilli || !widget.controller.itemNeedsRelease(ItemChange.reduce, line)) return true;
    if (_reduced case final reduced? when reduced.quantityMilli <= quantityMilli) return true;
    await changeSaleItem(
      context,
      widget.controller,
      line,
      ItemChange.reduce,
      quantityMilli: quantityMilli,
      fixedQuantity: true,
      apply: (releasedBy, quantity) {
        if (releasedBy != null) _reduced = (user: releasedBy, quantityMilli: quantity);
      },
    );
    return mounted && (_reduced?.quantityMilli ?? quantityMilli + 1) <= quantityMilli;
  }

  Future<void> _release() async {
    _collect();
    setState(() => _tried = true);
    if (!await _askReduction(_pendingOnly ? _quantityMilli : _allocatedMilli)) return;
    final incomplete = !_pendingOnly && _incomplete;
    final ok = _pendingOnly
        ? await widget.controller.releaseControlledPending(
            reason: _reason.text, quantityMilli: _quantityMilli, code: _code.text, pin: _pin.text, reducedBy: _reduced?.user)
        : await widget.controller.releaseControlledBatches(
            form: _form,
            allocations: _allocations,
            code: incomplete ? _code.text : null,
            pin: incomplete ? _pin.text : null,
            reducedBy: _reduced?.user,
          );
    _pin.clear();
    if (ok && mounted) Navigator.of(context).pop();
    if (mounted) {
      setState(() {});
      _focusProblem();
    }
  }

  static const _order = [
    'number', 'date', 'prescriberName', 'prescriberNumber', 'prescriberState', 'buyerName', 'buyerDocument',
    'buyerIssuer', 'buyerState', 'patientName', 'patientAge',
  ];
  final _focuses = <String, FocusNode>{};
  final _reasonFocus = FocusNode();
  final _codeFocus = FocusNode();
  final _pinFocus = FocusNode();
  final _releaseFocus = FocusNode();
  FocusNode _node(String name) => _focuses.putIfAbsent(name, FocusNode.new);

  /// Primeiro campo que falta (ou com problema); nos lotes, o código e o PIN quando o farmacêutico
  /// precisa liberar, ou o botão de lançar.
  void _focusProblem() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_pendingOnly) {
        (_reason.text.trim().isEmpty ? _reasonFocus : _code.text.trim().isEmpty ? _codeFocus : _pinFocus).requestFocus();
        return;
      }
      if (_step == 0) {
        final first = _order.where(_errors.containsKey).firstOrNull;
        if (first != null) _node(first).requestFocus();
        return;
      }
      if (_incomplete) {
        (_code.text.trim().isEmpty ? _codeFocus : _pinFocus).requestFocus();
      } else {
        _releaseFocus.requestFocus();
      }
    });
  }

  Widget _text(String name, String label, {Map<String, String> errors = const {}, double width = 240, TextInputType? keyboard,
      List<TextInputFormatter>? formatters, String? hint}) {
    return SizedBox(
      width: width,
      child: TextField(
        key: Key('rx-$name'),
        controller: _field(name),
        focusNode: _node(name),
        keyboardType: keyboard,
        inputFormatters: formatters,
        decoration: InputDecoration(labelText: label, hintText: hint, errorText: _tried ? errors[name] : null),
        onChanged: (_) => setState(_collect),
      ),
    );
  }

  /// Linha "rótulo: valor" do resumo da receita.
  Widget _fact(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 130, child: Text(label, style: const TextStyle(color: PdvColors.inkSoft, fontSize: 13))),
        Expanded(child: Text(value, style: const TextStyle(fontWeight: FontWeight.w600))),
      ],
    ),
  );

  /// Segunda etapa: o resumo da receita, a quantidade de cada lote (que precisa somar o total) e, só
  /// com a receita incompleta, a liberação do farmacêutico.
  List<Widget> _batchesStep(BuildContext context) {
    final total = _quantityMilli;
    final allocated = _allocatedMilli;
    final number = _form.number.trim();
    final difference = total - allocated;
    final sum = 'Soma dos lotes: ${formatMilli(allocated)} de ${formatMilli(total)}.';
    final errors = _errors;
    String or(String value, String empty) => value.trim().isEmpty ? empty : value.trim();
    return [
      _RxSection(
        title: 'Receita',
        child: Column(
          key: const Key('rx-summary'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _fact('Tipo', '${_form.type.label}${number.isEmpty ? '' : ' nº $number'}'),
            _fact('Prescritor', or(_form.prescriberName, 'não informado')),
            _fact('Comprador', or(_form.buyerName, 'não informado')),
            if (errors.isEmpty)
              Text(
                'Receita completa: fica registrada no nome de ${widget.controller.controlledResponsibleName(widget.pending.line)}.',
                key: const Key('rx-complete'),
                style: const TextStyle(color: PdvColors.ok, fontWeight: FontWeight.w600),
              ),
          ],
        ),
      ),
      _RxSection(
        title: 'Lotes (o que vence primeiro vem antes)',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (index, batch) in _batches.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(children: [
                  SizedBox(
                    width: 170,
                    child: NumberField(
                      key: Key('rx-batch-$index'),
                      controller: _batchField(batch.id),
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                      decoration: InputDecoration(
                        labelText: 'Quantidade',
                        errorText: (int.tryParse(_batchField(batch.id).text) ?? 0) * 1000 > batch.availableMilli
                            ? 'Saldo ${formatMilli(batch.availableMilli)}'
                            : null,
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text('Lote ${batch.number} · vence ${batch.expiresOn.split('-').reversed.join('/')} · '
                        'saldo ${formatMilli(batch.availableMilli)}'),
                  ),
                ]),
              ),
            Text(
              difference == 0
                  ? sum
                  : difference > 0
                      ? '$sum Faltam ${formatMilli(difference)}.'
                      : '$sum Passou ${formatMilli(-difference)}.',
              key: const Key('rx-batch-sum'),
              style: TextStyle(fontWeight: FontWeight.bold, color: difference == 0 ? null : Theme.of(context).colorScheme.error),
            ),
          ],
        ),
      ),
      if (errors.isNotEmpty) _pharmacistSection(context, 'Receita incompleta: falta ${missingPrescriptionText(errors)}.'),
    ];
  }

  /// Código e PIN do farmacêutico (receita incompleta ou venda sem saldo em lote).
  Widget _pharmacistSection(BuildContext context, String why) => _RxSection(
    title: 'Liberação do farmacêutico',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(why, key: const Key('rx-missing'), style: const TextStyle(fontWeight: FontWeight.w600, color: ControlledMark.orange)),
        const Text('A venda sai com os dados do SNGPC pendentes, para completar na retaguarda. Guarde a receita.'),
        const SizedBox(height: 12),
        Wrap(spacing: 16, runSpacing: 12, children: [
          SizedBox(
            width: 220,
            child: TextField(
              key: const Key('rx-code'),
              controller: _code,
              focusNode: _codeFocus,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Código do farmacêutico'),
              onSubmitted: (_) => _pinFocus.requestFocus(),
            ),
          ),
          SizedBox(
            width: 160,
            child: TextField(
              key: const Key('rx-pin'),
              controller: _pin,
              focusNode: _pinFocus,
              obscureText: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
              decoration: const InputDecoration(labelText: 'PIN'),
              onSubmitted: (_) => _release(),
            ),
          ),
        ]),
        FaceApproveButton(
          controller: widget.controller,
          onApproved: (code) {
            _code.text = code;
            _pin.clear();
            _release();
          },
        ),
      ],
    ),
  );

  static final _state = [
    FilteringTextInputFormatter.allow(RegExp('[A-Za-z]')),
    LengthLimitingTextInputFormatter(2),
  ];

  List<Widget> _prescriptionStep(BuildContext context, Map<String, String> errors) {
    final controller = widget.controller;
    final pending = widget.pending;
    return [
      _RxSection(
        title: 'Receita',
        child: Wrap(spacing: 16, runSpacing: 12, children: [
          SizedBox(
            width: 320,
            child: DropdownButtonFormField<PrescriptionType>(
              isExpanded: true,
              key: const Key('rx-type'),
              initialValue: _form.type,
              decoration: InputDecoration(
                labelText: 'Tipo de receita',
                helperText: _form.type == pending.suggestedType ? null : 'A lista pede ${pending.suggestedType.label}',
              ),
              items: [for (final type in PrescriptionType.values) DropdownMenuItem(value: type, child: Text(type.label))],
              onChanged: (value) => setState(() => _form.type = value ?? _form.type),
            ),
          ),
          _text('number', _form.type.isNotification ? 'Número da notificação' : 'Número da receita', errors: errors, width: 260),
          SizedBox(
            width: 220,
            child: DateField(
              key: const Key('rx-date'),
              controller: _field('date'),
              focusNode: _node('date'),
              label: 'Data da receita',
              errorText: _tried ? errors['date'] : null,
              lastDate: widget.controller.now,
              onChanged: (_) => setState(_collect),
            ),
          ),
        ]),
      ),
      _RxSection(
        title: 'Prescritor',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_customerPrescribers.isNotEmpty) ...[
              Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                const Text('Médicos do cliente:', style: TextStyle(fontWeight: FontWeight.w600)),
                for (final (index, professional) in _customerPrescribers.indexed)
                  ActionChip(
                    key: Key('rx-customer-prescriber-$index'),
                    avatar: const Icon(Icons.medical_services_outlined, size: 18),
                    label: Text(professional.label),
                    onPressed: () => _choosePrescriber(professional),
                  ),
              ]),
              const SizedBox(height: 12),
            ],
            SizedBox(
              width: 520,
              child: TextField(
                key: const Key('rx-prescriber-search'),
                controller: _prescriberSearch,
                decoration: const InputDecoration(labelText: 'Buscar no cadastro (nome ou número no conselho)'),
                onChanged: (value) => setState(() => _prescribers = controller.searchPrescribers(value)),
              ),
            ),
            if (_prescribers.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(spacing: 8, runSpacing: 6, children: [
                  for (final (index, professional) in _prescribers.indexed)
                    ActionChip(
                      key: Key('rx-prescriber-$index'),
                      label: Text(professional.label),
                      onPressed: () => _choosePrescriber(professional),
                    ),
                ]),
              )
            else if (_prescriberSearch.text.trim().length >= 2)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text('Nenhum prescritor encontrado. Preencha abaixo e cadastre.'),
              ),
            const SizedBox(height: 12),
            Wrap(spacing: 16, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
              _text('prescriberName', 'Nome do prescritor', errors: errors, width: 360),
              SizedBox(
                width: 150,
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  key: Key('rx-council-$_formVersion'),
                  initialValue: _form.prescriberCouncil,
                  decoration: const InputDecoration(labelText: 'Conselho'),
                  items: [for (final council in prescriberCouncils) DropdownMenuItem(value: council, child: Text(council))],
                  onChanged: (value) => setState(() => _form.prescriberCouncil = value ?? 'CRM'),
                ),
              ),
              _text('prescriberNumber', 'Número no conselho', errors: errors, width: 220),
              _text('prescriberState', 'UF', errors: errors, width: 100, formatters: _state),
              if (!controller.prescriberRegistered(_form))
                OutlinedButton(
                  key: const Key('rx-prescriber-save'),
                  onPressed: _registerPrescriber,
                  child: const Text('Cadastrar prescritor'),
                ),
            ]),
            if (_prescriberMessage != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(_prescriberMessage!, key: const Key('rx-prescriber-message')),
              ),
          ],
        ),
      ),
      _RxSection(
        title: _form.type.requiresBuyer ? 'Comprador' : 'Comprador (opcional no antimicrobiano)',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_customerMessage != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_customerMessage!, key: const Key('rx-customer-message')),
              ),
            Wrap(spacing: 16, runSpacing: 12, children: [
              _text('buyerName', 'Nome do comprador', errors: errors, width: 360),
              SizedBox(
                width: 180,
                child: DropdownButtonFormField<String>(
                  isExpanded: true,
                  key: Key('rx-document-type-$_formVersion'),
                  initialValue: _form.buyerDocumentType,
                  decoration: const InputDecoration(labelText: 'Documento'),
                  items: [
                    for (final entry in buyerDocumentTypes.entries) DropdownMenuItem(value: entry.key, child: Text(entry.value)),
                  ],
                  onChanged: (value) => setState(() => _form.buyerDocumentType = value ?? 'rg'),
                ),
              ),
              _text('buyerDocument', 'Número do documento', errors: errors, width: 240),
              _text('buyerIssuer', 'Órgão emissor', errors: errors, width: 180),
              _text('buyerState', 'UF', errors: errors, width: 100, formatters: _state),
            ]),
          ],
        ),
      ),
      _RxSection(
        title: _form.type == PrescriptionType.antimicrobial ? 'Paciente (idade e sexo obrigatórios)' : 'Paciente (opcional)',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_customer != null)
              TextButton(
                key: const Key('rx-patient-customer'),
                onPressed: _patientFromCustomer,
                child: const Text('O paciente é o cliente'),
              ),
            Wrap(spacing: 16, runSpacing: 12, children: [
              _text('patientName', 'Nome do paciente', errors: errors, width: 360),
              _text('patientAge', 'Idade', errors: errors, width: 120, keyboard: TextInputType.number,
                  formatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(3)]),
              SizedBox(
                width: 180,
                child: DropdownButtonFormField<String?>(
                  isExpanded: true,
                  key: Key('rx-patient-sex-$_formVersion'),
                  initialValue: _form.patientSex,
                  decoration: InputDecoration(labelText: 'Sexo', errorText: _tried ? errors['patientSex'] : null),
                  items: const [
                    DropdownMenuItem(value: null, child: Text('—')),
                    DropdownMenuItem(value: 'F', child: Text('Feminino')),
                    DropdownMenuItem(value: 'M', child: Text('Masculino')),
                  ],
                  onChanged: (value) => setState(() => _form.patientSex = value),
                ),
              ),
            ]),
          ],
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final pending = widget.pending;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final pendingOnly = _pendingOnly;
        final errors = pendingOnly ? const <String, String>{} : _errors;
        // Receita vencida ou com data no futuro: não segue nem com o farmacêutico.
        final dateBlocked = errors.containsKey('date') && _form.date != null;
        final notice = controller.notice;
        final sources = controller.prescriptionSources(pending);
        return PdvWindow(
          key: const Key('controlled-dialog'),
          title: 'Receita do controlado',
          subtitle: pending.product.name,
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              if (notice != null)
                Container(
                  key: const Key('controlled-notice'),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(PdvShape.field),
                  ),
                  child: Text('${notice.message} ${notice.action}'),
                ),
              Wrap(spacing: 16, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                SizedBox(
                  width: 200,
                  child: NumberField(
                    key: const Key('rx-quantity'),
                    controller: _quantity,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                    decoration: const InputDecoration(labelText: 'Quantidade total'),
                    onChanged: (_) => setState(_suggest),
                  ),
                ),
                if (!pendingOnly && _step == 0)
                  for (final (index, source) in sources.indexed)
                    OutlinedButton(
                      key: Key('rx-reuse-$index'),
                      onPressed: () => _reuse(source),
                      child: Text('Usar a receita de ${source.product.name}'),
                    ),
              ]),
              if (_reuseMessage != null && _step == 0) Text(_reuseMessage!, key: const Key('rx-reuse-message')),
              if (pendingOnly) ...[
                _RxSection(
                  title: 'Sem saldo em lote',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _batches.isEmpty
                            ? 'Não há saldo em lote deste controlado na cópia do terminal.'
                            : 'Nenhum lote tem saldo para essa quantidade.',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const Text(
                        'O farmacêutico pode liberar a venda com o estoque negativo. Ela fica pendente e os dados da receita '
                        'e do comprador são completados depois, na retaguarda, para o SNGPC. Guarde a receita.',
                      ),
                      const SizedBox(height: 8),
                      ReasonField(
                        pos: widget.controller,
                        place: 'controlled.pending',
                        fieldKey: const Key('rx-pending-reason'),
                        controller: _reason,
                        focusNode: _reasonFocus,
                        label: 'Motivo (por exemplo, nota de entrada ainda não lançada)',
                        errorText: _tried && _reason.text.trim().isEmpty ? 'Informe o motivo' : null,
                      ),
                    ],
                  ),
                ),
                _pharmacistSection(context, 'Venda sem saldo em lote.'),
              ] else if (_step == 1)
                ..._batchesStep(context)
              else
                ..._prescriptionStep(context, errors),
            ],
          ),
          actions: [
            const KeysHint(),
            if (!pendingOnly && _step == 1)
              TextButton(
                key: const Key('rx-back-prescription'),
                onPressed: () {
                  setState(() => _step = 0);
                  _focusProblem();
                },
                child: const Text('Voltar à receita'),
              )
            else
              TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Voltar')),
            // Faltando campo: dá para seguir assim, e o farmacêutico libera nos lotes.
            if (!pendingOnly && _step == 0 && _tried && errors.isNotEmpty && !dateBlocked)
              OutlinedButton(
                key: const Key('rx-next-incomplete'),
                onPressed: () {
                  setState(() => _step = 1);
                  _focusProblem();
                },
                child: const Text('Seguir sem completar'),
              ),
            if (!pendingOnly && _step == 0)
              FilledButton(key: const Key('rx-next'), onPressed: _toBatches, child: const Text('Continuar para os lotes'))
            else
              FilledButton(
                key: const Key('rx-release'),
                focusNode: _releaseFocus,
                onPressed: controller.busy || (!pendingOnly && _allocatedMilli != _quantityMilli) ? null : _release,
                child: Text(pendingOnly
                    ? 'Liberar pendente'
                    : errors.isEmpty
                        ? 'Lançar receita'
                        : 'Liberar com o farmacêutico'),
              ),
          ],
        );
      },
    );
  }
}

/// Bloco da janela da receita: título e os campos dele, num quadro branco.
class _RxSection extends StatelessWidget {
  const _RxSection({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
    decoration: BoxDecoration(
      color: PdvColors.surface,
      borderRadius: BorderRadius.circular(PdvShape.field),
      border: Border.all(color: PdvColors.line),
      boxShadow: PdvShape.shadow,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: PdvColors.ink)),
        const SizedBox(height: 10),
        child,
      ],
    ),
  );
}
