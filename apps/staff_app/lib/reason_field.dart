import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';

/// Campo de motivo do Suri Equipe: já vem com o motivo padrão da tela e, ao tocar, abre a lista dos
/// cadastrados na retaguarda (Motivos padrão). Dá sempre para digitar outro. Sem resposta da central,
/// é só o campo de digitar.
///
/// [place] é o código da tela, o mesmo de `apps/web/src/app/motivos-padrao/places.ts`.
class ReasonField extends StatefulWidget {
  const ReasonField({super.key, required this.app, required this.place, required this.controller, this.fieldKey, this.errorText, this.maxLength = 500});

  final AppController app;
  final String place;
  final TextEditingController controller;
  final Key? fieldKey;
  final String? errorText;
  final int maxLength;

  @override
  State<ReasonField> createState() => _ReasonFieldState();
}

class _ReasonFieldState extends State<ReasonField> {
  final _menu = MenuController();
  final _focus = FocusNode();
  List<String> _texts = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final reasons = await widget.app.standardReasons(widget.place, maxLength: widget.maxLength);
    if (!mounted) return;
    setState(() => _texts = reasons.texts);
    // Quem já começou a digitar não perde o que escreveu.
    if (widget.controller.text.isEmpty) widget.controller.text = reasons.preset ?? '';
  }

  void _choose(String text) {
    widget.controller.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    _menu.close();
    if (text.isEmpty) _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) => MenuAnchor(
    controller: _menu,
    childFocusNode: _focus,
    style: const MenuStyle(maximumSize: WidgetStatePropertyAll(Size(320, 280))),
    menuChildren: [
      for (final (index, text) in _texts.indexed)
        MenuItemButton(key: Key('reason-option-$index'), onPressed: () => _choose(text), child: Text(text)),
      MenuItemButton(
        key: const Key('reason-option-other'),
        leadingIcon: const Icon(Icons.edit_outlined, size: 18),
        onPressed: () => _choose(''),
        child: const Text('Outro motivo (digitar)'),
      ),
    ],
    child: TextField(
      key: widget.fieldKey,
      controller: widget.controller,
      focusNode: _focus,
      maxLength: widget.maxLength,
      maxLines: 3,
      minLines: 1,
      onTap: _texts.isEmpty ? null : _menu.open,
      onChanged: (_) => _menu.close(),
      decoration: InputDecoration(
        labelText: 'Motivo',
        errorText: widget.errorText,
        suffixIcon: _texts.isEmpty ? null : const Icon(Icons.arrow_drop_down),
      ),
    ),
  );
}
