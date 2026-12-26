import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../pos/pos_controller.dart';
import '../pos/pos_dialogs.dart' show showRegistrationRelease;
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import 'address_editor.dart';

/// Tipos de telefone (Celular, Casa, Trabalho, Outro).
const phoneLabels = {'mobile': 'Celular', 'home': 'Casa', 'work': 'Trabalho', 'other': 'Outro'};

/// Redes sociais do cadastro do cliente.
const socialNetworks = {
  'instagram': 'Instagram', 'facebook': 'Facebook', 'whatsapp': 'WhatsApp', 'telegram': 'Telegram', 'tiktok': 'TikTok', 'other': 'Outra',
};

/// (41) 99999-0000 ou (41) 3333-4444.
String phoneText(String digits) {
  final match = RegExp(r'^(\d{2})(\d{4,5})(\d{4})$').firstMatch(digits);
  return match == null ? digits : '(${match[1]}) ${match[2]}-${match[3]}';
}

/// Rua, número, complemento - bairro - cidade/UF.
String addressLine(Map<String, Object?> a) {
  final first = [a['street'], a['street_number']].whereType<String>().where((s) => s.isNotEmpty).join(', ');
  return [
    if (a['complement'] is String) '$first, ${a['complement']}' else first,
    if (a['district'] is String) a['district']! as String,
    '${a['city']}/${a['state']}',
  ].join(' - ');
}

/// Endereços (Casa, Trabalho, Outro) e telefones do cliente da venda, para conferir, incluir e
/// alterar (com internet). Sem a permissão de cadastrar cliente, pede a liberação do supervisor.
Future<void> showCustomerContactsDialog(BuildContext context, PosController controller, {required String customerId, required String name}) =>
    showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'contatos-cliente'), builder: (_) => _ContactsDialog(controller: controller, customerId: customerId, name: name));

class _ContactsDialog extends StatefulWidget {
  const _ContactsDialog({required this.controller, required this.customerId, required this.name});

  final PosController controller;
  final String customerId;
  final String name;

  @override
  State<_ContactsDialog> createState() => _ContactsDialogState();
}

class _ContactsDialogState extends State<_ContactsDialog> {
  /// O que está sendo editado: 'new-address', 'new-phone', 'new-social' ou o id do que já existe.
  String? _editing;
  String? _editingKind;
  final _address = AddressFields();
  final _phone = TextEditingController();
  String _phoneLabel = 'mobile';
  bool _whatsapp = true;
  final _handle = TextEditingController();
  String _network = 'instagram';
  bool _primary = false;
  bool _saving = false;
  bool _tried = false;
  String? _error;
  String? _authorizedBy;

  @override
  void dispose() {
    _address.dispose();
    _phone.dispose();
    _handle.dispose();
    super.dispose();
  }

  Future<bool> _allowed() async {
    if (widget.controller.can('pdv.customer_create') || _authorizedBy != null) return true;
    final released = await showRegistrationRelease(context, widget.controller, permission: 'pdv.customer_create', what: 'endereço do cliente');
    if (released == null) return false;
    _authorizedBy = released;
    return true;
  }

  Future<void> _start(String kind, Map<String, Object?>? current) async {
    if (!await _allowed() || !mounted) return;
    setState(() {
      _editingKind = kind;
      _editing = current?['id'] as String? ?? 'new-$kind';
      _error = null;
      _tried = false;
      _primary = current?['is_primary'] == true;
      if (kind == 'address') {
        for (final field in _address.all) {
          field.clear();
        }
        _address.label = 'home';
        if (current != null) _address.load(current);
      } else if (kind == 'social') {
        _handle.text = current?['handle'] as String? ?? '';
        _network = current?['network'] as String? ?? 'instagram';
      } else {
        _phone.text = current == null ? '' : phoneText(current['number']! as String);
        _phoneLabel = current?['label'] as String? ?? 'mobile';
        _whatsapp = current == null ? true : current['whatsapp'] == true;
      }
    });
  }

  Map<String, String> get _errors {
    if (_editingKind == 'address') return _address.errors();
    if (_editingKind == 'social') return {if (_handle.text.trim().isEmpty) 'social': 'Informe o número ou nickname'};
    final digits = _phone.text.replaceAll(RegExp(r'\D'), '');
    return {if (!RegExp(r'^\d{10,11}$').hasMatch(digits)) 'phone': 'Telefone com DDD (10 ou 11 dígitos)'};
  }

  Future<void> _save() async {
    setState(() => _tried = true);
    if (_errors.isNotEmpty) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final kind = _editingKind!;
    final code = await widget.controller.saveCustomerContact(
      customerId: widget.customerId,
      kind: kind,
      contactId: _editing!.startsWith('new-') ? null : _editing,
      data: kind == 'address'
          ? {..._address.toJson(), 'isPrimary': _primary}
          : kind == 'social'
          ? {'network': _network, 'handle': _handle.text.trim()}
          : {'label': _phoneLabel, 'number': _phone.text.replaceAll(RegExp(r'\D'), ''), 'whatsapp': _whatsapp, 'isPrimary': _primary},
      authorizedBy: _authorizedBy,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (code == null) {
        _editing = null;
        _editingKind = null;
      } else {
        final display = ErrorDisplay.fromCode(code);
        _error = '${display.message} ${display.action}';
      }
    });
  }

  Widget _addressForm() => Column(
    key: const Key('contacts-address-form'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      AddressEditor(
        fields: _address,
        postal: widget.controller.postal,
        errors: _tried ? _errors : const {},
        keyPrefix: 'contacts-address',
        onChanged: () => _tried ? setState(() {}) : null,
      ),
      CheckboxListTile(
        key: const Key('contacts-address-primary'),
        contentPadding: EdgeInsets.zero,
        value: _primary,
        onChanged: (value) => setState(() => _primary = value ?? false),
        title: const Text('Endereço principal (vai na nota e aparece primeiro na entrega)'),
      ),
    ],
  );

  Widget _phoneForm() => Column(
    key: const Key('contacts-phone-form'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      SegmentedButton<String>(
        key: const Key('contacts-phone-label'),
        segments: [for (final entry in phoneLabels.entries) ButtonSegment(value: entry.key, label: Text(entry.value))],
        selected: {_phoneLabel},
        onSelectionChanged: (value) => setState(() => _phoneLabel = value.first),
      ),
      TextField(
        key: const Key('contacts-phone-number'),
        controller: _phone,
        autofocus: true,
        keyboardType: TextInputType.phone,
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[\d() -]')), LengthLimitingTextInputFormatter(16)],
        decoration: InputDecoration(labelText: 'Telefone com DDD', errorText: _tried ? _errors['phone'] : null),
        onChanged: (_) => _tried ? setState(() {}) : null,
        onSubmitted: (_) => _save(),
      ),
      CheckboxListTile(
        key: const Key('contacts-phone-whatsapp'),
        contentPadding: EdgeInsets.zero,
        value: _whatsapp,
        onChanged: (value) => setState(() => _whatsapp = value ?? false),
        title: const Text('Tem WhatsApp'),
      ),
      CheckboxListTile(
        key: const Key('contacts-phone-primary'),
        contentPadding: EdgeInsets.zero,
        value: _primary,
        onChanged: (value) => setState(() => _primary = value ?? false),
        title: const Text('Telefone principal'),
      ),
    ],
  );

  Widget _socialForm() => Column(
    key: const Key('contacts-social-form'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      DropdownButtonFormField<String>(
        key: const Key('contacts-social-network'),
        initialValue: _network,
        decoration: const InputDecoration(labelText: 'Rede social'),
        items: [for (final entry in socialNetworks.entries) DropdownMenuItem(value: entry.key, child: Text(entry.value))],
        onChanged: (value) => setState(() => _network = value ?? 'instagram'),
      ),
      TextField(
        key: const Key('contacts-social-handle'),
        controller: _handle,
        autofocus: true,
        // Como o e-mail: o nickname fica como a pessoa digitou, sem caixa alta.
        keyboardType: TextInputType.emailAddress,
        inputFormatters: [LengthLimitingTextInputFormatter(100)],
        decoration: InputDecoration(labelText: 'Número ou nickname', errorText: _tried ? _errors['social'] : null),
        onChanged: (_) => _tried ? setState(() {}) : null,
        onSubmitted: (_) => _save(),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final contacts = widget.controller.customerContacts(widget.customerId);
        final editing = _editingKind != null;
        Widget tile(String kind, Map<String, Object?> item, String title, String subtitle) => ListTile(
          key: Key('contacts-$kind-${item['id']}'),
          contentPadding: EdgeInsets.zero,
          leading: Icon(switch (kind) {
            'address' => Icons.home_outlined,
            'social' => Icons.alternate_email,
            _ => Icons.phone_outlined,
          }),
          title: Text(item['is_primary'] == true ? '$title · principal' : title),
          subtitle: Text(subtitle),
          trailing: TextButton(
            key: Key('contacts-edit-${item['id']}'),
            onPressed: editing ? null : () => _start(kind, item),
            child: const Text('Alterar'),
          ),
        );
        return PdvWindow(
          key: const Key('customer-contacts'),
          title: 'Endereços, telefones e redes sociais',
          tags: [widget.name],
          size: PdvWindowSize.large,
          closeKey: const Key('customer-contacts-close'),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Text('Endereços', style: Theme.of(context).textTheme.titleMedium),
              if (contacts.addresses.isEmpty) const Text('Nenhum endereço cadastrado.', key: Key('contacts-no-address')),
              for (final a in contacts.addresses)
                tile('address', a, addressLabels[a['label']] ?? 'Endereço', [
                  addressLine(a),
                  if (a['reference'] is String) 'Referência: ${a['reference']}',
                ].join(' · ')),
              if (_editingKind == 'address') _addressForm(),
              const SizedBox(height: 8),
              Text('Telefones', style: Theme.of(context).textTheme.titleMedium),
              if (contacts.phones.isEmpty) const Text('Nenhum telefone cadastrado.', key: Key('contacts-no-phone')),
              for (final p in contacts.phones)
                tile('phone', p, phoneLabels[p['label']] ?? 'Telefone',
                    [phoneText(p['number']! as String), if (p['whatsapp'] == true) 'WhatsApp'].join(' · ')),
              if (_editingKind == 'phone') _phoneForm(),
              const SizedBox(height: 8),
              Text('Redes sociais', style: Theme.of(context).textTheme.titleMedium),
              if (contacts.socials.isEmpty) const Text('Nenhuma rede social cadastrada.', key: Key('contacts-no-social')),
              for (final s in contacts.socials) tile('social', s, socialNetworks[s['network']] ?? 'Rede social', s['handle']! as String),
              if (_editingKind == 'social') _socialForm(),
              if (_error != null) Text(_error!, key: const Key('contacts-error')),
            ],
          ),
          actions: editing
              ? [
                  TextButton(
                    key: const Key('contacts-cancel'),
                    onPressed: _saving ? null : () => setState(() {
                      _editing = null;
                      _editingKind = null;
                      _error = null;
                    }),
                    child: const Text('Cancelar'),
                  ),
                  FilledButton(
                    key: const Key('contacts-save'),
                    onPressed: _saving ? null : _save,
                    child: Text(_saving ? 'Gravando...' : 'Gravar'),
                  ),
                ]
              : [
                  OutlinedButton.icon(
                    key: const Key('contacts-add-social'),
                    onPressed: () => _start('social', null),
                    icon: const Icon(Icons.alternate_email),
                    label: const Text('Incluir rede social'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('contacts-add-phone'),
                    onPressed: () => _start('phone', null),
                    icon: const Icon(Icons.add_call),
                    label: const Text('Incluir telefone'),
                  ),
                  FilledButton.icon(
                    key: const Key('contacts-add-address'),
                    onPressed: () => _start('address', null),
                    icon: const Icon(Icons.add_home_outlined),
                    label: const Text('Incluir endereço'),
                  ),
                ],
        );
      },
    );
  }
}
