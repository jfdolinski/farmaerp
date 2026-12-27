import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../core/document.dart';
import '../core/error_display.dart';
import '../core/server_clock.dart';
import '../pos/pos_controller.dart';
import '../pos/pos_dialogs.dart' show showRegistrationRelease;
import '../ui/caps.dart';
import '../ui/date_field.dart';
import '../ui/pdv_window.dart';
import 'contacts_dialog.dart';

/// Correção do cadastro do cliente da venda (com internet): nome, documento, nascimento, e-mail,
/// dados da pessoa jurídica e consentimentos. Sem a permissão de cadastrar cliente, pede a
/// liberação do supervisor antes de abrir. Endereços e telefones ficam na janela própria.
Future<void> showCustomerEditDialog(BuildContext context, PosController controller, {required String customerId}) async {
  String? authorizedBy;
  if (!controller.can('pdv.customer_create')) {
    authorizedBy = await showRegistrationRelease(context, controller, permission: 'pdv.customer_create', what: 'cliente');
    if (authorizedBy == null || !context.mounted) return;
  }
  await showDialog<void>(
    context: context,
    routeSettings: const RouteSettings(name: 'editar-cliente'),
    builder: (_) => _EditDialog(controller: controller, customerId: customerId, authorizedBy: authorizedBy),
  );
}

class _EditDialog extends StatefulWidget {
  const _EditDialog({required this.controller, required this.customerId, this.authorizedBy});

  final PosController controller;
  final String customerId;
  final String? authorizedBy;

  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  final _name = TextEditingController();
  final _document = TextEditingController();
  final _tradeName = TextEditingController();
  final _stateRegistration = TextEditingController();
  final _email = TextEditingController();
  final _birth = TextEditingController();
  int? _ieIndicator;

  /// Forma de pagamento padrão (vazia: nenhuma).
  String? _paymentFormId;

  /// Só vai para a central se a pessoa trocou aqui: a cópia local pode ainda não ter a forma.
  bool _paymentFormChanged = false;
  bool _company = false;

  /// Consentimentos: null enquanto a central não responde (ou sem internet).
  Map<String, bool>? _consents;
  bool _loading = true;
  bool _saving = false;
  bool _tried = false;
  bool _found = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    final record = widget.controller.customerRecord(widget.customerId);
    if (record == null) {
      _found = false;
      _loading = false;
      return;
    }
    _company = record['person_type'] == 'company';
    _name.text = record['name'] as String? ?? '';
    _document.text = _documentText(record['document'] as String? ?? '');
    _tradeName.text = record['trade_name'] as String? ?? '';
    _stateRegistration.text = record['state_registration'] as String? ?? '';
    _ieIndicator = record['ie_indicator'] as int?;
    _paymentFormId = record['default_payment_form_id'] as String?;
    _email.text = record['email'] as String? ?? '';
    final birth = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(record['birth_date'] as String? ?? '');
    if (birth != null) _birth.text = '${birth[3]}/${birth[2]}/${birth[1]}';
    _load();
  }

  @override
  void dispose() {
    for (final field in [_name, _document, _tradeName, _stateRegistration, _email, _birth]) {
      field.dispose();
    }
    super.dispose();
  }

  /// 000.000.000-00 ou 00.000.000/0000-00, para conferir com o documento na mão do cliente.
  static String _documentText(String value) {
    final cpf = RegExp(r'^(\d{3})(\d{3})(\d{3})(\d{2})$').firstMatch(value);
    if (cpf != null) return '${cpf[1]}.${cpf[2]}.${cpf[3]}-${cpf[4]}';
    final cnpj = RegExp(r'^(.{2})(.{3})(.{3})(.{4})(\d{2})$').firstMatch(value);
    return cnpj == null ? value : '${cnpj[1]}.${cnpj[2]}.${cnpj[3]}/${cnpj[4]}-${cnpj[5]}';
  }

  Future<void> _load() async {
    final result = await widget.controller.customerConsents(widget.customerId, authorizedBy: widget.authorizedBy);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _consents = result.data;
      if (result.code != null) {
        final display = ErrorDisplay.fromCode(result.code!);
        _error = '${display.message} ${display.action}';
      }
    });
  }

  DateTime? get _birthDate {
    final match = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$').firstMatch(_birth.text.trim());
    if (match == null) return null;
    final day = int.parse(match[1]!), month = int.parse(match[2]!), year = int.parse(match[3]!);
    final value = DateTime(year, month, day);
    return value.day == day && value.month == month && year >= 1900 && !value.isAfter(pdvNow()) ? value : null;
  }

  static bool _validEmail(String value) => RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(value.trim());

  /// Campos com problema, conferidos aqui antes de ir à central.
  Map<String, String> get _errors => {
    if (_name.text.trim().length < 3) 'name': _company ? 'Informe a razão social' : 'Informe o nome completo',
    if (_company ? !isValidCnpj(_document.text) : !isValidCpf(_document.text)) 'document': _company ? 'CNPJ inválido' : 'CPF inválido',
    if (!_company && _birth.text.trim().isNotEmpty && _birthDate == null) 'birth': 'Data inválida (dd/mm/aaaa)',
    if (_email.text.trim().isNotEmpty && !_validEmail(_email.text)) 'email': 'E-mail inválido',
    if (_consents?['purchase_email'] == true && _email.text.trim().isEmpty) 'email': 'Informe o e-mail para receber as compras',
  };

  Future<void> _save() async {
    setState(() => _tried = true);
    if (_errors.isNotEmpty || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    String two(int value) => value.toString().padLeft(2, '0');
    final birth = _birthDate;
    final consents = _consents;
    final code = await widget.controller.updateCustomer(
      customerId: widget.customerId,
      authorizedBy: widget.authorizedBy,
      data: {
        'name': _name.text.trim(),
        'document': _document.text.trim(),
        'email': _email.text.trim().isEmpty ? null : _email.text.trim(),
        if (_company) ...{
          'tradeName': _tradeName.text.trim().isEmpty ? null : _tradeName.text.trim(),
          'stateRegistration': _stateRegistration.text.trim().isEmpty ? null : _stateRegistration.text.trim(),
          'ieIndicator': _ieIndicator?.toString(),
        } else
          'birthDate': birth == null ? null : '${birth.year}-${two(birth.month)}-${two(birth.day)}',
        if (_paymentFormChanged) 'defaultPaymentFormId': _paymentFormId,
        // Sem a resposta da central, os consentimentos ficam como estão.
        if (consents != null)
          'consents': {
            'cashback': consents['cashback'] == true,
            'marketing': consents['marketing'] == true,
            'purchaseEmail': consents['purchase_email'] == true,
            'whatsapp': consents['whatsapp'] == true,
          },
      },
    );
    if (!mounted) return;
    if (code == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      final display = ErrorDisplay.fromCode(code);
      _error = '${display.message} ${display.action}';
    });
  }

  Widget _field(String key, String label, TextEditingController controller, {TextInputType? keyboard, String? hint, bool autofocus = false}) => TextField(
    key: Key('customer-edit-$key'),
    controller: controller,
    autofocus: autofocus,
    keyboardType: keyboard,
    decoration: InputDecoration(labelText: label, hintText: hint, errorText: _tried ? _errors[key] : null),
    onChanged: (_) => _tried ? setState(() {}) : null,
  );

  Widget _consent(String purpose, String label) => CheckboxListTile(
    key: Key('customer-edit-$purpose'),
    contentPadding: EdgeInsets.zero,
    value: _consents![purpose] == true,
    onChanged: (value) => setState(() => _consents = {..._consents!, purpose: value ?? false}),
    title: Text(label),
  );

  @override
  Widget build(BuildContext context) {
    final name = _name.text.trim();
    return PdvWindow(
      key: const Key('customer-edit'),
      title: 'Editar cadastro',
      tags: [if (name.isNotEmpty) name],
      size: PdvWindowSize.large,
      closeKey: const Key('customer-edit-close'),
      content: !_found
          ? const Text('O cadastro deste cliente não está neste caixa. Identifique o cliente de novo.', key: Key('customer-edit-missing'))
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                if (_company) ...[
                  _field('name', 'Razão social', _name, autofocus: true),
                  _field('trade-name', 'Nome fantasia (opcional)', _tradeName),
                  _field('document', 'CNPJ', _document),
                  _field('ie', 'Inscrição estadual', _stateRegistration, hint: 'Números ou ISENTO'),
                  DropdownButtonFormField<int?>(
                    key: const Key('customer-edit-ie-indicator'),
                    initialValue: _ieIndicator,
                    decoration: const InputDecoration(labelText: 'Contribuinte do ICMS'),
                    items: const [
                      DropdownMenuItem(value: null, child: Text('Pela inscrição')),
                      DropdownMenuItem(value: 1, child: Text('Contribuinte')),
                      DropdownMenuItem(value: 2, child: Text('Isento')),
                      DropdownMenuItem(value: 9, child: Text('Não contribuinte')),
                    ],
                    onChanged: (value) => setState(() => _ieIndicator = value),
                  ),
                  _field('email', 'E-mail (opcional)', _email, keyboard: TextInputType.emailAddress),
                ] else ...[
                  _field('name', 'Nome completo', _name, autofocus: true),
                  _field('document', 'CPF', _document, keyboard: TextInputType.number),
                  _field('email', 'E-mail (opcional)', _email, keyboard: TextInputType.emailAddress),
                  DateField(
                    key: const Key('customer-edit-birth'),
                    controller: _birth,
                    label: 'Nascimento (opcional)',
                    errorText: _tried ? _errors['birth'] : null,
                    lastDate: pdvNow(),
                    onChanged: (_) => _tried ? setState(() {}) : null,
                  ),
                ],
                DropdownButtonFormField<String?>(
                  key: const Key('customer-edit-payment-form'),
                  initialValue: _paymentFormId,
                  decoration: const InputDecoration(labelText: 'Forma de pagamento padrão'),
                  items: [
                    const DropdownMenuItem(value: null, child: Text('Sem forma padrão')),
                    for (final form in widget.controller.database.paymentForms) DropdownMenuItem(value: form.id, child: Text(form.name)),
                    // Desativada na retaguarda: continua no cadastro até alguém trocar.
                    if (_paymentFormId != null && widget.controller.database.paymentForms.every((form) => form.id != _paymentFormId))
                      DropdownMenuItem(value: _paymentFormId, child: const Text('Forma desativada')),
                  ],
                  onChanged: (value) => setState(() {
                    _paymentFormId = value;
                    _paymentFormChanged = true;
                  }),
                ),
                if (_loading)
                  const Text('Buscando os consentimentos do cliente...', key: Key('customer-edit-loading'))
                else if (_consents != null) ...[
                  _consent('cashback', 'Aceita participar do cashback'),
                  _consent('marketing', 'Aceita receber ofertas'),
                  _consent('purchase_email', 'Aceita receber as compras por e-mail'),
                  _consent('whatsapp', 'Aceita receber mensagens pelo WhatsApp (nota da compra e avisos do crediário)'),
                  const Text('Os dados ficam protegidos (LGPD) e só são usados para as compras e o que o cliente aceitou acima.'),
                ],
                if (_error != null) Text(_error!, key: const Key('customer-edit-error')),
              ],
            ),
      actions: [
        if (_found)
          OutlinedButton.icon(
            key: const Key('customer-edit-contacts'),
            onPressed: _saving
                ? null
                : () => showCustomerContactsDialog(context, widget.controller, customerId: widget.customerId, name: name),
            icon: const Icon(Icons.home_work_outlined),
            label: const Text('Endereços, telefones e redes sociais'),
          ),
        if (_found)
          FilledButton(
            key: const Key('customer-edit-save'),
            onPressed: _saving || _loading ? null : _save,
            child: Text(_saving ? 'Gravando...' : 'Gravar'),
          ),
      ],
    );
  }
}
