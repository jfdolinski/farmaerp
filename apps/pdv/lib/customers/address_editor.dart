import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../ui/caps.dart';
import 'postal_service.dart';

/// Tipos de endereço (Casa, Trabalho, Outro).
const addressLabels = {'home': 'Casa', 'work': 'Trabalho', 'other': 'Outro'};

/// Campos de um endereço, para quem monta o formulário guardar e conferir.
class AddressFields {
  final postalCode = TextEditingController();
  final street = TextEditingController();
  final number = TextEditingController();
  final complement = TextEditingController();
  final district = TextEditingController();
  final city = TextEditingController();
  final cityCode = TextEditingController();
  final state = TextEditingController();
  final reference = TextEditingController();
  String label = 'home';

  List<TextEditingController> get all => [postalCode, street, number, complement, district, city, cityCode, state, reference];

  String _digits(TextEditingController field) => field.text.replaceAll(RegExp(r'\D'), '');
  String? _text(TextEditingController field) => field.text.trim().isEmpty ? null : field.text.trim();

  /// Nada digitado além da cidade da loja (que já vem preenchida).
  bool get isEmpty => [postalCode, street, number, complement, district, reference].every((f) => f.text.trim().isEmpty);

  /// Problemas do endereço. [complete] pede tudo o que a NF-e exige (pessoa jurídica).
  Map<String, String> errors({bool complete = false}) => {
    if (_digits(postalCode).isNotEmpty && _digits(postalCode).length != 8 || complete && _digits(postalCode).length != 8)
      'postalCode': 'CEP com 8 dígitos',
    if (street.text.trim().isEmpty) 'street': 'Informe a rua',
    // O mapa da entrega precisa do número: sem ele, "S/N" (botão Sem número).
    if (number.text.trim().isEmpty) 'streetNumber': 'Informe o número (ou Sem número)',
    if (complete && district.text.trim().isEmpty) 'district': 'Informe o bairro',
    if (city.text.trim().isEmpty) 'city': 'Informe a cidade',
    if (_digits(cityCode).isNotEmpty && _digits(cityCode).length != 7 || complete && _digits(cityCode).length != 7)
      'cityCode': 'Código IBGE com 7 dígitos',
    if (!RegExp(r'^[A-Za-z]{2}$').hasMatch(state.text.trim())) 'uf': 'UF com 2 letras',
  };

  /// No formato da central (cadastro do cliente e endereço avulso).
  Map<String, Object?> toJson({bool withLabel = true}) => {
    if (withLabel) 'label': label,
    'postalCode': _digits(postalCode).isEmpty ? null : _digits(postalCode),
    'street': _text(street),
    'streetNumber': _text(number),
    'complement': _text(complement),
    'district': _text(district),
    'city': _text(city),
    'cityCode': _digits(cityCode).isEmpty ? null : _digits(cityCode),
    'state': _text(state)?.toUpperCase(),
    if (withLabel) 'reference': _text(reference),
  };

  /// Preenche com um endereço que já existe (para alterar).
  void load(Map<String, Object?> address) {
    String text(String key) => (address[key] as String?) ?? '';
    postalCode.text = text('postal_code');
    street.text = text('street');
    number.text = text('street_number');
    complement.text = text('complement');
    district.text = text('district');
    city.text = text('city');
    cityCode.text = text('city_code');
    state.text = text('state');
    reference.text = text('reference');
    label = (address['label'] as String?) ?? 'home';
  }

  void dispose() {
    for (final field in all) {
      field.dispose();
    }
  }
}

/// Endereço no caixa, na ordem em que o cliente fala: CEP, número, complemento, referência e tipo.
/// O CEP preenche rua, bairro, cidade e UF (que ficam fora do caminho do Enter quando vieram do CEP);
/// sem CEP, a rua é procurada pelo nome na cidade (que começa com a cidade da loja).
class AddressEditor extends StatefulWidget {
  const AddressEditor({
    super.key,
    required this.fields,
    required this.postal,
    this.errors = const {},
    this.withLabel = true,
    this.keyPrefix = 'address',
    this.onChanged,
  });

  final AddressFields fields;
  final PostalService? postal;
  final Map<String, String> errors;

  /// Tipo (Casa, Trabalho, Outro) e ponto de referência: no endereço do cliente, sim; no da empresa, não.
  final bool withLabel;
  final String keyPrefix;
  final VoidCallback? onChanged;

  @override
  State<AddressEditor> createState() => _AddressEditorState();
}

class _AddressEditorState extends State<AddressEditor> {
  final _streetFocus = FocusNode();
  final _districtFocus = FocusNode();
  final _cityFocus = FocusNode();
  final _stateFocus = FocusNode();
  final _cityCodeFocus = FocusNode();
  final _numberFocus = FocusNode();
  String _lastCep = '';
  bool _looking = false;
  String? _notice;
  List<PostalAddress> _options = const [];
  Timer? _typing;
  int _sequence = 0;

  AddressFields get f => widget.fields;

  @override
  void initState() {
    super.initState();
    _lastCep = f.postalCode.text.replaceAll(RegExp(r'\D'), '');
    // Começa com a cidade da loja: a maioria das entregas é nela.
    final branch = widget.postal?.branchCity;
    if (branch != null && f.city.text.trim().isEmpty && f.state.text.trim().isEmpty) {
      f.city.text = branch.city;
      f.cityCode.text = branch.cityCode;
      f.state.text = branch.state;
    }
    _skipFilled(_lastCep.length == 8 && f.street.text.trim().isNotEmpty);
  }

  @override
  void dispose() {
    _typing?.cancel();
    for (final node in [_streetFocus, _districtFocus, _cityFocus, _stateFocus, _cityCodeFocus, _numberFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  /// O que veio do CEP sai do caminho do Enter (dá para clicar e corrigir).
  void _skipFilled(bool filled) {
    for (final node in [_streetFocus, _districtFocus, _cityFocus, _stateFocus, _cityCodeFocus]) {
      node.skipTraversal = filled;
    }
  }

  void _fill(PostalAddress address) {
    setState(() {
      f.postalCode.text = address.postalCode;
      _lastCep = address.postalCode;
      if (address.street != null) f.street.text = address.street!;
      f.district.text = address.district ?? '';
      f.city.text = address.city;
      f.cityCode.text = address.cityCode ?? '';
      f.state.text = address.state;
      _options = const [];
      _notice = null;
      _skipFilled(address.street != null);
    });
    widget.onChanged?.call();
    _numberFocus.requestFocus();
  }

  Future<void> _onCep(String value) async {
    final digits = value.replaceAll(RegExp(r'\D'), '');
    widget.onChanged?.call();
    if (digits.length != 8 || digits == _lastCep || widget.postal == null) return;
    _lastCep = digits;
    setState(() {
      _looking = true;
      _notice = null;
    });
    final address = await widget.postal!.find(digits);
    if (!mounted) return;
    setState(() => _looking = false);
    if (address != null) {
      _fill(address);
    } else {
      setState(() {
        _notice = 'CEP não encontrado. Preencha a rua (dá para procurar pelo nome).';
        _skipFilled(false);
      });
      _streetFocus.requestFocus();
    }
  }

  void _onStreet(String value) {
    widget.onChanged?.call();
    _typing?.cancel();
    final postal = widget.postal;
    final code = f.cityCode.text.replaceAll(RegExp(r'\D'), '');
    if (postal == null || value.trim().length < 3 || code.length != 7) {
      if (_options.isNotEmpty) setState(() => _options = const []);
      return;
    }
    final sequence = ++_sequence;
    _typing = Timer(const Duration(milliseconds: 300), () async {
      final found = await postal.searchStreets(state: f.state.text.trim(), city: f.city.text.trim(), cityCode: code, query: value);
      if (!mounted || sequence != _sequence) return;
      setState(() => _options = found.take(6).toList());
    });
  }

  @override
  Widget build(BuildContext context) {
    final errors = widget.errors;
    Widget field(
      String key,
      String label,
      TextEditingController controller, {
      FocusNode? focus,
      TextInputType? keyboard,
      List<TextInputFormatter>? formatters,
      ValueChanged<String>? onChanged,
      String? hint,
      Widget? suffix,
    }) =>
        TextField(
          key: Key('${widget.keyPrefix}-$key'),
          controller: controller,
          focusNode: focus,
          keyboardType: keyboard,
          inputFormatters: formatters,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(labelText: label, hintText: hint, errorText: errors[key], suffixIcon: suffix),
          onChanged: onChanged ?? (_) => widget.onChanged?.call(),
        );
    Widget row(List<(Widget, int)> cells) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [for (final (child, flex) in cells) Expanded(flex: flex, child: child)],
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        row([
          (
            field('postalCode', 'CEP', f.postalCode,
                keyboard: TextInputType.number,
                formatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(8)],
                onChanged: (value) => unawaited(_onCep(value))),
            2,
          ),
          // Casa sem número: "S/N" (o número é obrigatório para o mapa da entrega).
          (
            field('streetNumber', 'Número', f.number, focus: _numberFocus, hint: 'ou S/N',
                suffix: IconButton(
                  key: Key('${widget.keyPrefix}-no-number'),
                  tooltip: 'SEM NÚMERO',
                  icon: const Icon(Icons.not_listed_location_outlined),
                  onPressed: () {
                    f.number.text = 'S/N';
                    widget.onChanged?.call();
                    setState(() {});
                  },
                )),
            1,
          ),
          (field('complement', 'Complemento', f.complement, hint: 'ap., bloco, casa'), 2),
        ]),
        if (_looking) const Text('Procurando o CEP...', key: Key('address-looking')),
        if (_notice != null) Text(_notice!, key: Key('${widget.keyPrefix}-notice')),
        if (widget.withLabel) ...[
          field('reference', 'Ponto de referência', f.reference, hint: 'portão azul, ao lado da padaria'),
          SegmentedButton<String>(
            key: Key('${widget.keyPrefix}-label'),
            segments: [for (final entry in addressLabels.entries) ButtonSegment(value: entry.key, label: Text(entry.value))],
            selected: {f.label},
            onSelectionChanged: (value) {
              setState(() => f.label = value.first);
              widget.onChanged?.call();
            },
          ),
        ],
        row([
          (field('street', 'Rua', f.street, focus: _streetFocus, onChanged: _onStreet), 3),
          (field('district', 'Bairro', f.district, focus: _districtFocus), 2),
        ]),
        if (_options.isNotEmpty)
          Card(
            key: Key('${widget.keyPrefix}-streets'),
            margin: EdgeInsets.zero,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final option in _options)
                  ListTile(
                    dense: true,
                    title: Text(option.street ?? ''),
                    subtitle: Text([
                      if (option.district != null) option.district!,
                      'CEP ${option.postalCode.substring(0, 5)}-${option.postalCode.substring(5)}',
                    ].join(' · ')),
                    onTap: () => _fill(option),
                  ),
              ],
            ),
          ),
        row([
          (field('city', 'Cidade', f.city, focus: _cityFocus), 3),
          (
            field('uf', 'UF', f.state,
                focus: _stateFocus, formatters: [LengthLimitingTextInputFormatter(2), UpperCaseFormatter()]),
            1,
          ),
          (
            field('cityCode', 'Código IBGE', f.cityCode,
                focus: _cityCodeFocus,
                keyboard: TextInputType.number,
                formatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(7)]),
            2,
          ),
        ]),
      ],
    );
  }
}
