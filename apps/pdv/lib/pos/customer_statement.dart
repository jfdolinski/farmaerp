import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../core/error_display.dart';
import '../customers/customer_service.dart';
import '../terminal/terminal_api.dart' show ApiException;
import '../ui/caps.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_window.dart';
import 'cart.dart';
import 'money.dart';

/// Extrato do cliente na tela toda: os números do ano em cartões e, em tabelas, as compras dos
/// últimos 30 dias e os produtos que ele costuma repetir. Busca na central uma vez, ao abrir.
class CustomerStatement extends StatelessWidget {
  const CustomerStatement({super.key, required this.customer, required this.history});

  final SaleCustomer customer;
  final Future<CustomerHistory> history;

  static String _two(int value) => value.toString().padLeft(2, '0');
  static String date(DateTime value) {
    final local = value.toLocal();
    return '${_two(local.day)}/${_two(local.month)}/${local.year}';
  }

  @override
  Widget build(BuildContext context) {
    return PdvWindow(
      key: const Key('customer-history'),
      title: 'Extrato de ${customer.name}',
      tags: [
        'Código ${customer.code}',
        if (customer.documentMasked != null) customer.documentMasked!,
        if (customer.abcCurve != null) 'Curva ${customer.abcCurve}',
      ],
      closeKey: const Key('customer-history-close'),
      // As tabelas e os cartões rolam dentro do corpo (o _Body tem a própria rolagem).
      scroll: false,
      content: FutureBuilder<CustomerHistory>(
        future: history,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            final error = snapshot.error;
            final code = error is ApiException
                ? (const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code)
                : 'FA000';
            final display = ErrorDisplay.fromCode(code);
            return Center(
              child: Text(
                '${display.message} ${display.action}',
                key: const Key('customer-history-error'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 18),
              ),
            );
          }
          final data = snapshot.data;
          if (data == null) return const Align(alignment: Alignment.topCenter, child: LinearProgressIndicator());
          return _Body(customer: customer, history: data);
        },
      ),
    );
  }
}

class _Body extends StatelessWidget {
  const _Body({required this.customer, required this.history});

  final SaleCustomer customer;
  final CustomerHistory history;

  @override
  Widget build(BuildContext context) {
    final credit = customer.credit;
    final cards = <Widget>[
      PdvFigure(
        key: const Key('customer-history-ticket'),
        label: 'Ticket médio 12 meses',
        value: history.averageTicketCents == null ? 'Sem compras' : formatCents(history.averageTicketCents!),
      ),
      PdvFigure(label: 'Compras em 12 meses', value: '${history.sales12m}'),
      PdvFigure(label: 'Total em 12 meses', value: formatCents(history.total12mCents)),
      PdvFigure(
        label: 'Última compra',
        value: history.lastPurchaseAt == null ? 'Nenhuma' : CustomerStatement.date(history.lastPurchaseAt!),
      ),
      if (credit != null)
        PdvFigure(
          key: const Key('customer-history-credit'),
          label: 'Crediário',
          value: credit.blocked ? 'Bloqueado' : 'Limite ${formatCents(credit.limitCents)}',
          warning: credit.blocked,
        ),
    ];
    final recent = PdvTable(
      key: const Key('customer-history-recent'),
      layoutKey: 'customer.recent',
      title: 'Compras dos últimos 30 dias',
      empty: 'Nenhuma compra nos últimos 30 dias.',
      columns: const ['Data', 'Venda', 'Filial', 'Itens', 'Total'],
      numeric: const {3, 4},
      rows: [
        for (final sale in history.recent)
          [CustomerStatement.date(sale.soldAt), sale.code, sale.branchName, '${sale.items}', formatCents(sale.totalCents)],
      ],
    );
    final recurring = PdvTable(
      key: const Key('customer-history-recurring'),
      layoutKey: 'customer.recurring',
      title: 'Produtos que o cliente repete (180 dias)',
      empty: 'Nenhum produto comprado mais de uma vez.',
      columns: const ['Produto', 'Compras', 'Quantidade', 'Última compra'],
      numeric: const {1, 2},
      rowKeys: [for (final item in history.recurring) Key('customer-history-${item.productId}')],
      rows: [
        for (final item in history.recurring)
          [item.name, '${item.purchases}', formatMilli(item.quantityMilli), CustomerStatement.date(item.lastAt)],
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1100;
        return SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PdvFigureGrid(
                children: [
                  for (var i = 0; i < cards.length; i += 1)
                    PdvAppear(delay: PdvMotion.stagger * i, child: cards[i]),
                ],
              ),
              const SizedBox(height: 24),
              if (wide)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: recent),
                    const SizedBox(width: 16),
                    Expanded(child: recurring),
                  ],
                )
              else ...[
                recent,
                const SizedBox(height: 16),
                recurring,
              ],
            ],
          ),
        );
      },
    );
  }
}
