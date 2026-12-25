import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../ui/caps.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_window.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'split_bill.dart';

/// Dividir a conta (Ctrl+D): em quantas pessoas, com o valor de cada parte (os centavos que sobram
/// vão na primeira). Confirmado, o pagamento segue uma pessoa de cada vez; continua uma venda só.
/// A divisão começa depois de a janela fechar (o "CPF na nota?" do pagamento abre por cima, sem
/// disputar com esta janela).
Future<void> showSplitBillDialog(BuildContext context, PosController controller) async {
  if (!controller.canSplit || controller.cart.splitCount != null) return;
  final count = await showDialog<int>(context: context, routeSettings: const RouteSettings(name: 'dividir-conta'), builder: (_) => _SplitBillDialog(controller: controller));
  if (count != null) controller.startSplit(count);
}

class _SplitBillDialog extends StatefulWidget {
  const _SplitBillDialog({required this.controller});

  final PosController controller;

  @override
  State<_SplitBillDialog> createState() => _SplitBillDialogState();
}

class _SplitBillDialogState extends State<_SplitBillDialog> {
  final _people = TextEditingController(text: '2');

  @override
  void dispose() {
    _people.dispose();
    super.dispose();
  }

  int? get _count {
    final value = int.tryParse(_people.text.trim());
    final balance = widget.controller.cart.remainingCents;
    if (value == null || value < splitMinPeople || value > splitMaxPeople || balance < value) return null;
    return value;
  }

  void _confirm() {
    final count = _count;
    if (count == null) return;
    Navigator.of(context).pop(count);
  }

  @override
  Widget build(BuildContext context) {
    final balance = widget.controller.cart.remainingCents;
    final count = _count;
    final shares = count == null ? const <int>[] : splitShares(balance, count);
    return PdvWindow(
      key: const Key('split-dialog'),
      size: PdvWindowSize.compact,
      title: 'Dividir a conta',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Valor a dividir: ${formatCents(balance)}', key: const Key('split-balance'), style: Theme.of(context).textTheme.titleMedium),
          NumberField(
            key: const Key('split-people'),
            controller: _people,
            autofocus: true,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(2)],
            decoration: InputDecoration(
              labelText: 'Quantas pessoas?',
              errorText: count == null ? 'De $splitMinPeople a $splitMaxPeople pessoas.' : null,
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _confirm(),
          ),
          if (count != null) ...[
            Text(
              shares.first == shares.last
                  ? '$count partes de ${formatCents(shares.first)}'
                  : 'Pessoa 1 paga ${formatCents(shares.first)} e as outras ${formatCents(shares.last)}',
              key: const Key('split-summary'),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const Text('Depois, o pagamento vai uma pessoa de cada vez, cada uma na forma que quiser. É uma venda e uma nota só.'),
          ],
        ],
      ),
      actions: [
        const KeysHint(enter: 'divide'),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
        FilledButton(key: const Key('split-confirm'), onPressed: count == null ? null : _confirm, child: const Text('Dividir')),
      ],
    );
  }
}
