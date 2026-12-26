import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../ui/caps.dart';
import 'pos_controller.dart';

/// Campo de motivo de todas as janelas do caixa: já vem com o motivo padrão da tela e, ao tocar (ou na
/// seta para baixo), abre a lista dos cadastrados na retaguarda (Motivos padrão). Dá sempre para
/// digitar outro. Os motivos descem com a configuração da filial, então funciona sem internet; sem
/// nenhum cadastrado, é só o campo de digitar.
///
/// [place] é o código da tela, o mesmo de `apps/web/src/app/motivos-padrao/places.ts` (um teste de lá
/// confere os dois lados).
class ReasonField extends StatefulWidget {
  const ReasonField({
    super.key,
    required this.pos,
    required this.place,
    required this.controller,
    this.fieldKey,
    this.label = 'Motivo',
    this.errorText,
    this.minLength = 1,
    this.maxLength = 500,
    this.focusNode,
    this.enabled = true,
    this.autofocus = false,
    this.onSubmitted,
  });

  final PosController pos;
  final String place;
  final TextEditingController controller;
  final Key? fieldKey;
  final String label;
  final String? errorText;
  final int minLength;
  final int maxLength;
  final FocusNode? focusNode;
  final bool enabled;
  final bool autofocus;
  final ValueChanged<String>? onSubmitted;

  @override
  State<ReasonField> createState() => _ReasonFieldState();
}

class _ReasonFieldState extends State<ReasonField> {
  final _menu = MenuController();
  final _firstItem = FocusNode();
  FocusNode? _ownFocus;
  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());
  late final ({List<String> texts, String? preset}) _reasons = widget.pos.database.standardReasonsFor(
    widget.place,
    minLength: widget.minLength,
    maxLength: widget.maxLength,
  );

  @override
  void initState() {
    super.initState();
    if (widget.enabled && widget.controller.text.isEmpty) widget.controller.text = _reasons.preset ?? '';
  }

  @override
  void dispose() {
    _firstItem.dispose();
    _ownFocus?.dispose();
    super.dispose();
  }

  void _choose(String text) {
    widget.controller.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    _menu.close();
    _focus.requestFocus();
  }

  void _openFromKeyboard() {
    _menu.open();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _menu.isOpen) _firstItem.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final texts = _reasons.texts;
    final open = widget.enabled && texts.isNotEmpty;
    final field = TextField(
      key: widget.fieldKey,
      controller: widget.controller,
      focusNode: _focus,
      enabled: widget.enabled,
      autofocus: widget.autofocus,
      maxLength: widget.maxLength,
      onSubmitted: widget.onSubmitted,
      onTap: open ? _menu.open : null,
      onChanged: open ? (_) => _menu.close() : null,
      decoration: InputDecoration(
        labelText: widget.label,
        errorText: widget.errorText,
        suffixIcon: open ? const Icon(Icons.arrow_drop_down) : null,
      ),
    );
    if (!open) return field;
    return MenuAnchor(
      controller: _menu,
      childFocusNode: _focus,
      style: const MenuStyle(maximumSize: WidgetStatePropertyAll(Size(520, 320))),
      menuChildren: [
        for (final (index, text) in texts.indexed)
          MenuItemButton(
            key: Key('reason-option-$index'),
            focusNode: index == 0 ? _firstItem : null,
            onPressed: () => _choose(text),
            child: Text(text),
          ),
        MenuItemButton(
          key: const Key('reason-option-other'),
          leadingIcon: const Icon(Icons.edit_outlined, size: 18),
          onPressed: () => _choose(''),
          child: const Text('Outro motivo (digitar)'),
        ),
      ],
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.arrowDown): _openFromKeyboard},
        child: field,
      ),
    );
  }
}
