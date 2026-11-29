import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../local/local_database.dart';
import '../ui/caps.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_window.dart';
import 'money.dart';
import 'pos_controller.dart';

const _statusLabels = {
  'active': 'Ativo',
  'on_order': 'Por encomenda',
  'blocked': 'Bloqueado para compra',
  'inactive': 'Inativo',
};

/// Quem vê compras vê o custo (a mesma regra da retaguarda).
const costPermission = 'purchases.view';

String _two(int value) => value.toString().padLeft(2, '0');
String _date(DateTime value) {
  final local = value.toLocal();
  return '${_two(local.day)}/${_two(local.month)}/${local.year}';
}

/// Informações do produto que o terminal tem (sem internet também), no padrão do extrato do cliente:
/// preço, oferta, custo médio e estoque em cartões; o cadastro, os códigos de barras e os lotes em tabelas.
Future<void> showProductInfo(BuildContext context, PosController controller, SaleProduct product) {
  final data = controller.database.productDetails(product.id);
  return showDialog<void>(
    context: context,
    builder: (context) => PdvWindow(
      key: const Key('product-info'),
      title: product.name,
      tags: ['Código ${product.code}'],
      closeKey: const Key('product-info-close'),
      // Os cartões e as tabelas rolam dentro do corpo.
      scroll: false,
      content: data == null
          ? const Center(child: Text('Este produto não está mais na cópia do terminal.', style: TextStyle(fontSize: 18)))
          : _Body(
              data: data,
              offer: controller.offerFor(product),
              // No autoatendimento quem está na tela é o cliente: custo nunca.
              showCost: controller.screen != 'self_service' && controller.can(costPermission),
            ),
    ),
  );
}

class _Body extends StatelessWidget {
  const _Body({required this.data, required this.offer, required this.showCost});

  final Map<String, Object?> data;
  final ({int priceCents, String name, DateTime? until})? offer;
  final bool showCost;

  @override
  Widget build(BuildContext context) {
    String text(String key) {
      final value = data[key];
      return value == null || '$value'.isEmpty ? '—' : '$value';
    }

    final price = data['price_cents'] as int?;
    final cost = data['average_cost_cents'] as int?;
    final stock = data['stock_milli'] as int?;
    final bp = data['max_discount_bp'] as int?;
    final until = DateTime.tryParse(data['max_discount_until'] as String? ?? '');
    final barcodes = (data['barcodes'] as List).cast<Map<String, Object?>>();
    final batches = (data['batches'] as List).cast<Map<String, Object?>>();
    final current = offer;

    final cards = <Widget>[
      PdvFigure(
        key: const Key('product-info-price'),
        label: 'Preço',
        value: price == null ? 'Sem preço' : formatCents(price),
        muted: price == null,
      ),
      PdvFigure(
        key: const Key('product-info-offer'),
        label: 'Oferta',
        value: current == null ? 'Sem oferta' : formatCents(current.priceCents),
        muted: current == null,
        detail: current == null
            ? null
            : [current.name, if (current.until != null) 'até ${_date(current.until!)}'].join(' · '),
      ),
      PdvFigure(
        key: const Key('product-info-cost'),
        label: 'Custo médio',
        value: !showCost ? 'Sem permissão' : (cost == null ? 'Sem custo' : formatCents(cost)),
        muted: !showCost || cost == null,
      ),
      PdvFigure(
        key: const Key('product-info-stock'),
        label: 'Estoque na cópia local',
        value: stock == null ? 'Sem saldo' : formatMilli(stock),
        muted: stock == null,
      ),
    ];

    final percent = bp == null ? null : formatCents(bp).replaceFirst('R\$ ', '');
    final details = <(String, String)>[
      ('Código', '${data['code']}'),
      ('Unidade', text('unit')),
      ('Princípio ativo', text('active_ingredient')),
      ('Fabricante', text('manufacturer')),
      ('Situação na loja', _statusLabels[data['status']] ?? text('status')),
      ('Desconto máximo', percent == null ? 'Sem regra' : '$percent%${until == null ? '' : ' até ${_date(until)}'}'),
      ('Controlado', data['controlled_class'] == null ? 'Não' : 'Lista ${data['controlled_class']}'),
      ('Registro no MS', text('ms_registration')),
      ('NCM', text('ncm')),
      ('CEST', text('cest')),
      ('Fracionamento', data['fraction_milli'] == null || data['fraction_milli'] == 1000
          ? 'Não'
          : 'Unidade de ${formatMilli(data['fraction_milli']! as int)}'),
      ('Exige lote', data['batch_required'] == true ? 'Sim' : 'Não'),
    ];
    final registration = PdvTable(
      key: const Key('product-info-details'),
      title: 'Cadastro',
      empty: '',
      columns: const ['Informação', 'Valor'],
      rowKeys: [for (final (label, _) in details) Key('info-$label')],
      rows: [
        for (final (label, value) in details) [label, value],
      ],
    );
    final codes = PdvTable(
      key: const Key('product-info-barcodes'),
      title: 'Códigos de barras',
      empty: 'Nenhum código de barras.',
      columns: const ['Código', 'Principal', 'Vale'],
      numeric: const {2},
      rows: [
        for (final barcode in barcodes)
          [
            '${barcode['code']}',
            barcode['primary'] == true ? 'Sim' : 'Não',
            barcode['fraction_milli'] == null ? '1' : formatMilli(barcode['fraction_milli']! as int),
          ],
      ],
    );
    final lots = PdvTable(
      key: const Key('product-info-batches'),
      title: 'Lotes',
      empty: 'Nenhum lote na cópia local.',
      columns: const ['Lote', 'Vence', 'Saldo'],
      numeric: const {2},
      rows: [
        for (final batch in batches)
          [
            '${batch['number']}',
            (batch['expires_on'] as String).split('-').reversed.join('/'),
            formatMilli(batch['quantity_milli']! as int),
          ],
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1100;
        return SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 16,
                runSpacing: 16,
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
                    Expanded(child: registration),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [codes, const SizedBox(height: 16), lots],
                      ),
                    ),
                  ],
                )
              else ...[
                registration,
                const SizedBox(height: 16),
                codes,
                const SizedBox(height: 16),
                lots,
              ],
            ],
          ),
        );
      },
    );
  }
}
