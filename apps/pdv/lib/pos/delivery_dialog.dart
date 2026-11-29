import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import 'pos_controller.dart';

/// Entrega da venda (F5): endereço, contato, telefone e observação. Com o cliente identificado, vem o
/// endereço e o telefone do cadastro. A entrega sobe com a venda e a central manda ao Flow.
Future<void> showDeliveryDialog(BuildContext context, PosController controller) {
  if (!controller.canDeliver && controller.cart.orderNote == null) return Future.value();
  controller.clearNotice();
  return showDialog<void>(context: context, builder: (_) => _DeliveryDialog(controller: controller));
}

class _DeliveryDialog extends StatefulWidget {
  const _DeliveryDialog({required this.controller});

  final PosController controller;

  @override
  State<_DeliveryDialog> createState() => _DeliveryDialogState();
}

class _DeliveryDialogState extends State<_DeliveryDialog> {
  late final TextEditingController _address;
  late final TextEditingController _contact;
  late final TextEditingController _phone;
  late final TextEditingController _note;
  final _contactFocus = FocusNode();
  final _phoneFocus = FocusNode();
  final _noteFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    final cart = widget.controller.cart;
    final current = cart.delivery;
    final customer = cart.customer;
    _address = TextEditingController(text: current?.address ?? customer?.address ?? '');
    _contact = TextEditingController(text: current?.contactName ?? customer?.name ?? '');
    _phone = TextEditingController(text: current?.phone ?? customer?.phone ?? '');
    _note = TextEditingController(text: current?.note ?? '');
  }

  @override
  void dispose() {
    for (final controller in [_address, _contact, _phone, _note]) {
      controller.dispose();
    }
    for (final node in [_contactFocus, _phoneFocus, _noteFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  void _save() {
    final ok = widget.controller.setDelivery(
      address: _address.text,
      contactName: _contact.text,
      phone: _phone.text,
      note: _note.text,
    );
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final notice = controller.notice;
    final flow = controller.cart.orderNote != null;
    return PdvWindow(
      key: const Key('delivery-dialog'),
      size: PdvWindowSize.compact,
      title: 'Entrega',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (flow)
            const Text('Esta venda veio de um pedido do Flow, que já cuida da entrega.', key: Key('delivery-flow'))
          else
            const Text('A entrega vai com a venda para o Flow, que chama o entregador.'),
          if (notice != null)
            Container(
              key: const Key('delivery-notice'),
              padding: const EdgeInsets.all(8),
              color: Theme.of(context).colorScheme.errorContainer,
              child: Text('${notice.message} ${notice.action}'),
            ),
          if (!flow) ...[
            TextField(
              key: const Key('delivery-address'),
              controller: _address,
              autofocus: true,
              maxLength: 500,
              decoration: const InputDecoration(labelText: 'Endereço (rua, número, complemento e bairro)'),
              onSubmitted: (_) => _contactFocus.requestFocus(),
            ),
            TextField(
              key: const Key('delivery-contact'),
              controller: _contact,
              focusNode: _contactFocus,
              maxLength: 120,
              decoration: const InputDecoration(labelText: 'Quem recebe'),
              onSubmitted: (_) => _phoneFocus.requestFocus(),
            ),
            TextField(
              key: const Key('delivery-phone'),
              controller: _phone,
              focusNode: _phoneFocus,
              keyboardType: TextInputType.phone,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9() -]')), LengthLimitingTextInputFormatter(16)],
              decoration: const InputDecoration(labelText: 'Telefone com DDD'),
              onSubmitted: (_) => _noteFocus.requestFocus(),
            ),
            TextField(
              key: const Key('delivery-note'),
              controller: _note,
              focusNode: _noteFocus,
              maxLength: 500,
              decoration: const InputDecoration(labelText: 'Observação (troco, portão, horário)'),
              onSubmitted: (_) => _save(),
            ),
          ],
        ],
      ),
      actions: [
        if (!flow && controller.cart.delivery != null)
          TextButton(
            key: const Key('delivery-remove'),
            onPressed: () {
              controller.clearDelivery();
              Navigator.pop(context);
            },
            child: const Text('Tirar a entrega'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        if (!flow) FilledButton(key: const Key('delivery-save'), onPressed: _save, child: const Text('Salvar a entrega')),
      ],
    );
  }
}
