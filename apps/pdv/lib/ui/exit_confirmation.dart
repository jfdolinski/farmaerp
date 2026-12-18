import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart' hide Text;

import 'caps.dart';
import 'pdv_window.dart';

/// Pergunta antes de fechar o PDV pelo X da janela (Windows e Linux): um clique sem querer no X
/// não derruba o caixa no meio do atendimento. O Enter cai no Cancelar; só o "Fechar o PDV" fecha.
/// As saídas do próprio PDV (atualização, segunda janela) não passam por aqui.
class ExitConfirmation extends StatefulWidget {
  const ExitConfirmation({super.key, required this.child});

  final Widget child;

  @override
  State<ExitConfirmation> createState() => _ExitConfirmationState();
}

class _ExitConfirmationState extends State<ExitConfirmation> {
  late final AppLifecycleListener _lifecycle;

  /// A pergunta já está aberta: outro clique no X não abre a segunda.
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onExitRequested: _onExitRequested);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<AppExitResponse> _onExitRequested() async {
    if (!mounted || _asking) return AppExitResponse.cancel;
    _asking = true;
    try {
      final close = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => PdvWindow(
          key: const Key('exit-ask'),
          size: PdvWindowSize.compact,
          title: 'Fechar o PDV?',
          content: const Text('Quer mesmo fechar o PDV?'),
          onClose: () => Navigator.of(dialogContext).pop(false),
          actions: [
            TextButton(
              key: const Key('exit-confirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Fechar o PDV'),
            ),
            FilledButton(
              key: const Key('exit-cancel'),
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancelar'),
            ),
          ],
        ),
      );
      // Fechou sem responder (Esc, clique fora): fica no PDV.
      return close == true ? AppExitResponse.exit : AppExitResponse.cancel;
    } finally {
      _asking = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
