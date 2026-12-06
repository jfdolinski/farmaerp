import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../core/error_display.dart';
import '../local/local_database.dart';
import '../terminal/terminal_api.dart';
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
/// Com a permissão, os preços da concorrência vêm do Catálogo na hora (só com internet).
Future<void> showProductInfo(BuildContext context, PosController controller, SaleProduct product) {
  final data = controller.database.productDetails(product.id);
  final competitor = controller.canSeeCompetitorPrices ? controller.loadCompetitorPrices(product) : null;
  // A tabela mostra o erro; a consulta pode terminar antes de a janela abrir.
  competitor?.ignore();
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
              competitor: competitor,
            ),
    ),
  );
}

class _Body extends StatelessWidget {
  const _Body({required this.data, required this.offer, required this.showCost, this.competitor});

  final Map<String, Object?> data;
  final ({int priceCents, String name, DateTime? until})? offer;
  final bool showCost;

  /// Consulta dos preços da concorrência; null quando o operador não vê.
  final Future<Map<String, dynamic>>? competitor;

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
              if (competitor != null) ...[
                const SizedBox(height: 16),
                _CompetitorPrices(future: competitor!),
              ],
            ],
          ),
        );
      },
    );
  }
}

int _cents(Object? value) => ((value as num) * 100).round();

String _moneyOrDash(Object? value) => value is num ? formatCents(_cents(value)) : '—';

String _distance(Object? value) =>
    value is num ? '${value.toStringAsFixed(value == value.roundToDouble() ? 0 : 2).replaceAll('.', ',')} km' : '—';

String _dateTime(Object? value) {
  final parsed = value is String ? DateTime.tryParse(value) : null;
  if (parsed == null) return '—';
  final local = parsed.toLocal();
  return '${_date(local)} ${_two(local.hour)}:${_two(local.minute)}';
}

/// Preços da concorrência (do Catálogo, na hora): as vendas da cidade da filial primeiro, depois as
/// outras, com menor, média e maior no título. Sem internet ou com erro, a mensagem fica na tabela.
class _CompetitorPrices extends StatelessWidget {
  const _CompetitorPrices({required this.future});

  final Future<Map<String, dynamic>> future;

  static const _title = 'Preços da concorrência';
  static const _columns = ['Data', 'Estabelecimento', 'Endereço', 'Descrição na nota', 'NCM', 'Nº doc.', 'Distância', 'Tabela', 'Desconto', 'Pago'];

  PdvTable _message(String text) => PdvTable(
        key: const Key('product-info-competitors'),
        title: _title,
        empty: text,
        columns: _columns,
        rows: const [],
      );

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Map<String, dynamic>>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) return _message('Consultando o Catálogo...');
        final error = snapshot.error;
        if (error != null) {
          final display = ErrorDisplay.fromCode(error is ApiException ? error.code : 'FA000', traceId: error is ApiException ? error.traceId : null);
          return _message('${display.message} ${display.action} (${display.reference})');
        }
        final items = (snapshot.data!['items'] as List? ?? const []).cast<Map<String, dynamic>>();
        final item = items.isEmpty ? null : items.first;
        final prices = (item?['prices'] as List? ?? const []).cast<Map<String, dynamic>>();
        final all = item?['all'] as Map<String, dynamic>?;
        final title = all == null
            ? _title
            : '$_title: menor ${_moneyOrDash(all['min'])}, média ${_moneyOrDash(all['average'])}, maior ${_moneyOrDash(all['max'])}';
        return PdvTable(
          key: const Key('product-info-competitors'),
          title: title,
          empty: 'Nenhum preço da concorrência no Catálogo para este produto.',
          columns: _columns,
          numeric: const {6, 7, 8, 9},
          rows: [
            for (final price in prices)
              [
                _dateTime(price['sold_at']),
                '${price['store_name'] ?? ''}',
                [
                  '${price['address'] ?? ''}',
                  [price['city'], price['state']].where((part) => part != null && '$part'.isNotEmpty).join('/'),
                ].where((part) => part.isNotEmpty).join(' · '),
                '${price['description'] ?? ''}',
                '${price['ncm'] ?? ''}',
                '${price['doc_number'] ?? ''}',
                _distance(price['distance_km']),
                _moneyOrDash(price['list_price']),
                _moneyOrDash(price['discount']),
                _moneyOrDash(price['price']),
              ],
          ],
        );
      },
    );
  }
}
