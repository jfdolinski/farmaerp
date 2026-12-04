import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../pos/pos_controller.dart';
import '../pos/pos_dialogs.dart';
import '../ui/caps.dart';
import 'display_server.dart';

/// Permissão de criar e trocar o PIN do cliente (a central confere de novo).
const customerPinPermission = 'customers.pin';

/// Faixa do caixa para o que o cliente faz no tablet: confirmar o CPF e pedir o PIN. Sem nada para
/// fazer, não ocupa espaço. Não tira o foco do campo de código.
class CustomerBar extends StatelessWidget {
  const CustomerBar({super.key, required this.controller, required this.server});

  final PosController controller;
  final DisplayServer server;

  Future<void> _askPin(BuildContext context) async {
    final customer = controller.cart.customer?.id;
    var responsible = controller.can(customerPinPermission) ? controller.actor?.id : null;
    responsible ??= await showRegistrationRelease(context, controller, permission: customerPinPermission, what: 'PIN do cliente');
    // A venda pode ter mudado enquanto pedia a liberação.
    if (responsible != null && customer != null && controller.cart.customer?.id == customer) server.askPin(responsible);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([server, controller]),
    builder: (context, _) {
      final cpf = server.requestedCpf;
      final List<Widget> content;
      if (cpf != null) {
        final onInvoice = server.requestedOnInvoice;
        content = [
          Expanded(
            child: Text(
              onInvoice ? 'O cliente pôs o CPF $cpf na nota e tem cadastro.' : 'O cliente informou o CPF $cpf no tablet.',
              key: const Key('customer-bar-cpf'),
            ),
          ),
          TextButton(key: const Key('customer-bar-refuse'), onPressed: server.refuseCpf, child: Text(onInvoice ? 'Só na nota' : 'Recusar')),
          const SizedBox(width: 8),
          FilledButton(
            key: const Key('customer-bar-accept'),
            onPressed: server.acceptCpf,
            child: Text(onInvoice ? 'Identificar o cliente' : 'Usar na venda'),
          ),
        ];
      } else if (server.choosingPin) {
        content = [
          const Expanded(child: Text('O cliente está escolhendo o PIN no tablet.', key: Key('customer-bar-choosing'))),
          TextButton(key: const Key('customer-bar-cancel'), onPressed: server.cancelPin, child: const Text('Cancelar')),
        ];
      } else if (server.canAskPin) {
        content = [
          const Expanded(child: Text('Tablet do cliente conectado.')),
          TextButton(key: const Key('customer-bar-pin'), onPressed: () => _askPin(context), child: const Text('Criar ou trocar o PIN do cliente')),
        ];
      } else {
        return const SizedBox.shrink();
      }
      return ExcludeFocus(
        child: Material(
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6), child: Row(children: content)),
        ),
      );
    },
  );
}
