import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../scan/scan_dialog.dart';
import '../ui/caps.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_window.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart' show ReleaseDialog;
import 'remote_release.dart';

/// Conferir quantidade (Ctrl+Q): para quantidades grandes, o operador digita quantas vezes o código
/// vale e lê (ou digita) o código. Fica na auditoria da venda.
Future<void> showCheckoutQuantityDialog(BuildContext context, PosController controller) {
  if (!controller.cart.checkout || controller.paying) return Future.value();
  controller.clearNotice();
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'conferencia'), builder: (_) => _CheckoutQuantityDialog(controller: controller));
}

class _CheckoutQuantityDialog extends StatefulWidget {
  const _CheckoutQuantityDialog({required this.controller});

  final PosController controller;

  @override
  State<_CheckoutQuantityDialog> createState() => _CheckoutQuantityDialogState();
}

class _CheckoutQuantityDialogState extends State<_CheckoutQuantityDialog> {
  final _quantity = TextEditingController();
  final _code = TextEditingController();
  final _quantityFocus = FocusNode();
  final _codeFocus = FocusNode();

  @override
  void dispose() {
    _quantity.dispose();
    _code.dispose();
    _quantityFocus.dispose();
    _codeFocus.dispose();
    super.dispose();
  }

  void _confirm() {
    final reads = int.tryParse(_quantity.text.trim()) ?? 0;
    if (widget.controller.checkoutQuantity(_code.text, reads)) {
      Navigator.of(context).pop();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final field = reads <= 0 ? _quantity : _code;
      (reads <= 0 ? _quantityFocus : _codeFocus).requestFocus();
      selectAllText(field);
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final notice = controller.notice;
        return PdvWindow(
          key: const Key('checkout-quantity-dialog'),
          title: 'Conferir quantidade',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 10,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (notice != null)
                Container(
                  key: const Key('checkout-quantity-notice'),
                  padding: const EdgeInsets.all(8),
                  color: Theme.of(context).colorScheme.errorContainer,
                  child: Text('${notice.message} ${notice.action}'),
                ),
              const Text('Para quantidades grandes: informe quantas unidades e leia o código uma vez. Fica registrado na auditoria da venda.'),
              NumberField(
                key: const Key('checkout-quantity'),
                controller: _quantity,
                focusNode: _quantityFocus,
                autofocus: true,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(5)],
                decoration: const InputDecoration(
                  labelText: 'Quantidade',
                  helperText: 'Vale como ler o código esse número de vezes.',
                ),
                onSubmitted: (_) => _codeFocus.requestFocus(),
              ),
              TextField(
                key: const Key('checkout-code'),
                controller: _code,
                focusNode: _codeFocus,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: 'Código de barras ou código do produto',
                  prefixIcon: ScanIcon.orNull(
                    context,
                    onCode: (code) {
                      _code.text = code;
                      _confirm();
                    },
                  ),
                ),
                onSubmitted: (_) => _confirm(),
              ),
            ],
          ),
          actions: [
            const KeysHint(),
            TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
            FilledButton(key: const Key('checkout-quantity-confirm'), onPressed: _confirm, child: const Text('Conferir')),
          ],
        );
      },
    );
  }
}

/// Finalizar sem conferir tudo: quem tem "Liberar venda de orçamento sem conferência" digita o
/// código e o PIN. Fica na auditoria da venda.
Future<void> showCheckoutReleaseDialog(BuildContext context, PosController controller) {
  final pending = controller.cart.checkoutPending;
  return showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => ReleaseDialog(
      controller: controller,
      title: 'Finalizar sem conferência',
      message: [
        'Estes itens do orçamento ainda não foram conferidos:',
        for (final line in pending)
          '• ${line.product.name} (${line.product.soldByWeight ? line.quantityText : 'falta ${formatMilli(line.uncheckedMilli)} de ${formatMilli(line.quantityMilli)}'})',
      ].join('\n'),
      needsSupervisor: true,
      supervisorHint: 'Quem tem "Liberar venda de orçamento sem conferência" digita o código e o PIN.',
      confirmLabel: 'Liberar',
      remote: (
        permission: 'pdv.checkout_release',
        description: releaseSummary('Venda de orçamento sem conferência: ${pending.length == 1 ? '1 item' : '${pending.length} itens'} sem conferir'),
        limitType: null,
        value: null,
      ),
      onConfirm: (code, pin) => controller.releaseCheckout(code, pin),
    ),
  );
}
