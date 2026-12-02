import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import 'cart.dart';
import 'money.dart';
import 'pos_controller.dart';

/// Situação da entrega contada pelo Flow (ou, antes, a do envio).
String deliveryStatusText(Map<String, dynamic> d) {
  switch (d['flow_status']) {
    case 'assigned':
      return 'No romaneio, aguardando a saída';
    case 'accepted':
      return 'Aceita pelo Flow';
    case 'out_for_delivery':
      return 'Saiu para entrega';
    case 'delivered':
      return 'Entregue';
    case 'failed':
      return 'Não entregue (nova tentativa ou cancelar a venda)';
    case 'cancelled':
      return 'Cancelada no Flow';
  }
  return switch (d['status']) {
    'pending' => 'Aguardando envio ao Flow',
    'sent' => 'Enviada ao Flow${d['external_id'] == null ? '' : ' (${d['external_id']})'}',
    'failed' => 'O Flow recusou',
    'cancelled' || 'cancel_pending' || 'cancel_sent' => 'Venda cancelada',
    _ => '${d['status'] ?? ''}',
  };
}

int _cents(Object? value) => value == null ? 0 : ((value as num) * 100).round();
String _methodLabel(String code) => PaymentMethod.values.firstWhere((m) => m.code == code, orElse: () => PaymentMethod.cash).label;

/// Controle de entregas (Ctrl+E): as entregas da loja que esperam a baixa e as do dia, com a situação
/// do Flow, o pagamento combinado e o troco; a baixa (como combinado ou com o que mudou); e os pedidos
/// do Flow vendidos (pago no Flow ou não). Precisa de internet para a lista.
Future<void> showDeliveriesDialog(BuildContext context, PosController controller) =>
    showDialog<void>(context: context, builder: (_) => _DeliveriesDialog(controller: controller));

class _DeliveriesDialog extends StatefulWidget {
  const _DeliveriesDialog({required this.controller});

  final PosController controller;

  @override
  State<_DeliveriesDialog> createState() => _DeliveriesDialogState();
}

class _DeliveriesDialogState extends State<_DeliveriesDialog> {
  Map<String, dynamic>? _data;
  String? _error;
  bool _loading = true;

  /// Entrega com o recebimento aberto para alterar, e os valores por forma.
  String? _editing;
  final _amounts = {for (final method in deliveryMethods) method: TextEditingController()};
  String? _rowError;
  String? _done;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final field in _amounts.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final result = await widget.controller.loadDeliveries();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _data = result.data;
      _error = result.code == null ? null : '${ErrorDisplay.fromCode(result.code!).message} ${ErrorDisplay.fromCode(result.code!).action}';
    });
  }

  Future<void> _settle(Map<String, dynamic> item, List<({PaymentMethod method, int cents})> receipts) async {
    setState(() {
      _saving = true;
      _rowError = null;
    });
    final code = await widget.controller.settleDelivery(item, receipts);
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (code == null) {
        _done = 'Venda ${item['sale_code']} baixada. Troco de volta: ${formatCents(_cents(item['change_out']))}.';
        _editing = null;
        // Mostra já como finalizada; a central confirma na próxima consulta.
        item['settled_at'] = DateTime.now().toIso8601String();
        item['receipts'] = [for (final r in receipts) {'method': r.method.code, 'amount': r.cents / 100}];
      } else {
        final display = ErrorDisplay.fromCode(code);
        _rowError = '${display.message} ${display.action}';
      }
    });
  }

  List<({PaymentMethod method, int cents})> _planned(Map<String, dynamic> item) => [
    for (final p in (item['planned'] as List? ?? const []).cast<Map<String, dynamic>>())
      (method: PaymentMethod.values.firstWhere((m) => m.code == p['method']), cents: _cents(p['amount'])),
  ];

  Widget _row(Map<String, dynamic> item) {
    final onDelivery = item['payment_on_delivery'] == true;
    // Baixada aqui e ainda não confirmada pela central também conta como finalizada.
    final settled = item['settled_at'] != null || widget.controller.database.deliverySettledHere(item['id'] as String);
    final canceled = item['canceled'] == true;
    final otherTerminal = widget.controller.deliveryWithOtherCashier(item);
    final planned = _planned(item);
    final editing = _editing == item['id'];
    final situation = canceled
        ? 'Venda cancelada'
        : !onDelivery
            ? 'Pago na loja'
            : settled && (item['receipts'] as List? ?? const []).isEmpty
                ? 'Finalizada neste caixa (a central confirma na sincronização)'
            : settled
                ? 'Finalizada · ${(item['receipts'] as List? ?? const []).cast<Map<String, dynamic>>().map((r) => '${_methodLabel(r['method'] as String)} ${formatCents(_cents(r['amount']))}').join(', ')}'
                : otherTerminal
                    ? item['settle_session_id'] == null ? 'Com o caixa da venda (turno aberto)' : 'Com o ${item['settle_terminal'] ?? 'outro caixa'}'
                    : 'Aguardando a baixa';
    return Card(
      key: Key('deliveries-row-${item['id']}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Venda ${item['sale_code']} · ${formatCents(_cents(item['total']))}${item['customer_name'] == null ? '' : ' · ${item['customer_name']}'}',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                Chip(key: Key('deliveries-situation-${item['id']}'), label: Text(situation)),
              ],
            ),
            Text('${deliveryModes[item['mode']] ?? 'Normal'}: ${item['address']}${item['reference'] == null ? '' : ' · ref.: ${item['reference']}'}'),
            Text(deliveryStatusText(item), key: Key('deliveries-status-${item['id']}')),
            if (item['route_code'] != null || item['driver_name'] != null)
              Text(
                [
                  if (item['route_code'] != null) 'Romaneio ${item['route_code']}',
                  if (item['driver_name'] != null) 'entregador: ${item['driver_name']}',
                ].join(' · '),
                key: Key('deliveries-route-${item['id']}'),
              ),
            if (onDelivery)
              Text(
                'A receber: ${formatCents(_cents(item['due']))} (${planned.map((p) => '${p.method.label} ${formatCents(p.cents)}').join(', ')})'
                '${_cents(item['change_out']) > 0 ? ' · troco com o entregador: ${formatCents(_cents(item['change_out']))}' : ''}',
              ),
            if (onDelivery && !settled && !canceled && !otherTerminal && widget.controller.session != null) ...[
              if (editing) ...[
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    for (final method in deliveryMethods)
                      SizedBox(
                        width: 180,
                        child: TextField(
                          key: Key('deliveries-amount-${method.code}'),
                          controller: _amounts[method],
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[\d,.]'))],
                          decoration: InputDecoration(labelText: method.label, prefixText: 'R\$ '),
                        ),
                      ),
                  ],
                ),
                Row(
                  spacing: 10,
                  children: [
                    FilledButton(
                      key: const Key('deliveries-save-changed'),
                      onPressed: _saving
                          ? null
                          : () => _settle(item, [
                              for (final entry in _amounts.entries)
                                if ((parseCents(entry.value.text) ?? 0) > 0) (method: entry.key, cents: parseCents(entry.value.text)!),
                            ]),
                      child: const Text('Baixar com estes valores'),
                    ),
                    TextButton(onPressed: () => setState(() => _editing = null), child: const Text('Voltar')),
                  ],
                ),
              ] else
                Row(
                  spacing: 10,
                  children: [
                    FilledButton.icon(
                      key: Key('deliveries-settle-${item['id']}'),
                      onPressed: _saving ? null : () => _settle(item, planned),
                      icon: const Icon(Icons.task_alt),
                      label: const Text('Baixar como combinado'),
                    ),
                    OutlinedButton.icon(
                      key: Key('deliveries-change-${item['id']}'),
                      onPressed: _saving
                          ? null
                          : () => setState(() {
                              _editing = item['id'] as String;
                              _rowError = null;
                              for (final entry in _amounts.entries) {
                                final value = planned.where((p) => p.method == entry.key).fold(0, (sum, p) => sum + p.cents);
                                entry.value.text = value == 0 ? '' : formatCents(value).replaceAll('R\$', '').trim();
                              }
                            }),
                      icon: const Icon(Icons.edit_note),
                      label: const Text('Alterar recebimento'),
                    ),
                  ],
                ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final deliveries = (_data?['deliveries'] as List? ?? const []).cast<Map<String, dynamic>>();
    final orders = (_data?['flow_orders'] as List? ?? const []).cast<Map<String, dynamic>>();
    final waiting = deliveries.where((d) => d['payment_on_delivery'] == true && d['settled_at'] == null && d['canceled'] != true).length;
    return PdvWindow(
      key: const Key('deliveries-dialog'),
      title: 'Entregas',
      subtitle: 'As que esperam a baixa e as de hoje. A situação e o romaneio vêm do Flow.',
      tags: [if (_data != null) waiting == 1 ? '1 aguardando a baixa' : '$waiting aguardando a baixa'],
      closeKey: const Key('deliveries-close'),
      content: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                if (_error != null) Text(_error!, key: const Key('deliveries-error')),
                if (_done != null) Text(_done!, key: const Key('deliveries-done')),
                if (_rowError != null) Text(_rowError!, key: const Key('deliveries-row-error')),
                if (_data != null && deliveries.isEmpty && orders.isEmpty)
                  const Text('Nenhuma entrega aguardando nem de hoje.', key: Key('deliveries-empty')),
                for (final item in deliveries) _row(item),
                if (orders.isNotEmpty) ...[
                  Text('Pedidos do Flow vendidos hoje', style: Theme.of(context).textTheme.titleMedium),
                  for (final order in orders)
                    ListTile(
                      key: Key('deliveries-flow-${order['sale_id']}'),
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.storefront_outlined),
                      title: Text('Venda ${order['sale_code']} · pedido ${order['order']} · ${formatCents(_cents(order['total']))}'),
                      subtitle: Text('${order['prepaid'] == true ? 'Pago no Flow' : 'Pagamento no caixa'} · ${order['address'] ?? ''}'),
                    ),
                ],
              ],
            ),
      actions: [
        OutlinedButton.icon(
          key: const Key('deliveries-refresh'),
          onPressed: _loading ? null : _load,
          icon: const Icon(Icons.refresh),
          label: const Text('Atualizar'),
        ),
      ],
    );
  }
}
