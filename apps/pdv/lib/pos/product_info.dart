import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../local/local_database.dart';
import '../terminal/terminal_api.dart';
import '../ui/caps.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_window.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'purchase_request_dialog.dart';
import 'controlled_mark.dart';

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
    routeSettings: const RouteSettings(name: 'produto'),
    builder: (context) => CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): () {
          if (controller.canRequestPurchase) {
            showPurchaseRequestDialog(context, controller, product: product);
          }
        },
      },
      child: PdvWindow(
        key: const Key('product-info'),
        // Anotar a falta ou encomendar para o cliente, já com este produto.
        actions: [
          if (controller.canRequestPurchase)
            OutlinedButton.icon(
              key: const Key('product-info-request'),
              onPressed: () => showPurchaseRequestDialog(context, controller, product: product),
              icon: const Icon(Icons.sticky_note_2_outlined),
              label: const Text('Anotar ou encomendar (Ctrl+N)'),
            ),
        ],
        title: product.name,
        titleLeading: product.controlledClass == null
            ? null
            : ControlledMark(key: const Key('product-info-controlled'), controlledClass: product.controlledClass!, size: 26),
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
    ),
  );
}

/// Cores da comparação entre os cartões de preço: o menor azul, o seguinte verde, os do meio amarelos
/// e o maior vermelho. Valores iguais ficam com a mesma cor; com menos de dois valores diferentes, sem cor.
const priceToneLowest = Color(0xFF1F5FBF);
const priceToneSecond = Color(0xFF1E7A46);
const priceToneMiddle = Color(0xFFD4A20A);
const priceToneHighest = Color(0xFFB3261E);

Map<String, Color> priceTones(Map<String, int?> cents) {
  final present = {for (final entry in cents.entries) if (entry.value != null) entry.key: entry.value!};
  final distinct = present.values.toSet().toList()..sort();
  if (distinct.length < 2) return const {};
  Color tone(int value) {
    final rank = distinct.indexOf(value);
    if (rank == 0) return priceToneLowest;
    if (rank == distinct.length - 1) return priceToneHighest;
    if (rank == 1) return priceToneSecond;
    return priceToneMiddle;
  }

  return {for (final entry in present.entries) entry.key: tone(entry.value)};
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
    final future = competitor;
    if (future == null) return _page(context, null);
    return FutureBuilder<Map<String, dynamic>>(
      future: future,
      builder: (context, snapshot) => _page(context, snapshot),
    );
  }

  /// A tela inteira. [snapshot] é a consulta da concorrência (null: o operador não vê).
  Widget _page(BuildContext context, AsyncSnapshot<Map<String, dynamic>>? snapshot) {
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

    // Concorrência: o primeiro item da resposta (é um produto só).
    final loaded = snapshot != null && snapshot.connectionState == ConnectionState.done && snapshot.error == null;
    final items = loaded ? (snapshot.data!['items'] as List? ?? const []).cast<Map<String, dynamic>>() : const <Map<String, dynamic>>[];
    final all = items.isEmpty ? null : items.first['all'] as Map<String, dynamic>?;
    int? centsOf(String key) => all?[key] is num ? _cents(all![key]) : null;
    final competitorMin = centsOf('min');
    final competitorAverage = centsOf('average');
    final competitorMax = centsOf('max');
    final tones = priceTones({
      'price': price,
      'offer': current?.priceCents,
      'min': competitorMin,
      'average': competitorAverage,
      'max': competitorMax,
    });
    String competitorEmpty() => snapshot == null || snapshot.connectionState != ConnectionState.done
        ? 'Consultando...'
        : (snapshot.error != null ? 'Sem consulta' : 'Sem preços');

    final count = all?['count'];
    final cards = <Widget>[
      PdvFigure(
        key: const Key('product-info-price'),
        label: 'Preço',
        value: price == null ? 'Sem preço' : formatCents(price),
        muted: price == null,
        accent: tones['price'],
      ),
      PdvFigure(
        key: const Key('product-info-offer'),
        label: 'Oferta',
        value: current == null ? 'Sem oferta' : formatCents(current.priceCents),
        muted: current == null,
        accent: tones['offer'],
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
        label: 'Estoque local',
        value: stock == null ? 'Sem saldo' : formatMilli(stock),
        muted: stock == null,
      ),
      if (snapshot != null) ...[
        for (final (key, label, value) in [
          ('min', 'Menor concorrente', competitorMin),
          ('average', 'Média concorrentes', competitorAverage),
          ('max', 'Maior concorrente', competitorMax),
        ])
          PdvFigure(
            key: Key('product-info-competitor-$key'),
            label: label,
            value: value == null ? competitorEmpty() : formatCents(value),
            muted: value == null,
            accent: tones[key],
            detail: value == null || count == null ? null : '$count ${count == 1 ? 'venda' : 'vendas'}',
          ),
      ],
    ];

    final percent = bp == null ? null : formatCents(bp).replaceFirst('R\$ ', '');
    final details = <(String, String)>[
      ('Código', '${data['code']}'),
      ('Unidade', text('unit')),
      ('Princípio ativo', text('active_ingredient')),
      ('Fabricante', text('manufacturer')),
      ('Situação na loja', _statusLabels[data['status']] ?? text('status')),
      ('Curva ABC', data['abc_curve'] == null ? 'Sem curva' : '${data['abc_curve']}'),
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
      layoutKey: 'product.barcodes',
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
      layoutKey: 'product.batches',
      title: 'Lotes',
      empty: 'Nenhum lote na loja.',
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
              PdvFigureGrid(
                children: [
                  for (var i = 0; i < cards.length; i += 1)
                    PdvAppear(delay: PdvMotion.stagger * i, child: cards[i]),
                ],
              ),
              // A tabela dos concorrentes logo depois dos cartões.
              if (snapshot != null) ...[
                const SizedBox(height: 16),
                _competitorTable(snapshot),
              ],
              const SizedBox(height: 16),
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

const _competitorColumns = ['Data', 'Estabelecimento', 'Endereço', 'Descrição na nota', 'NCM', 'Nº doc.', 'Distância', 'Tabela', 'Desconto', 'Pago'];

/// Preços da concorrência (do Catálogo, na hora): as vendas da cidade da filial primeiro, depois as
/// outras. Sem internet ou com erro, a mensagem fica na tabela.
Widget _competitorTable(AsyncSnapshot<Map<String, dynamic>> snapshot) {
  PdvTable message(String text) => PdvTable(
        key: const Key('product-info-competitors'),
        title: 'Preços da concorrência',
        empty: text,
        columns: _competitorColumns,
        rows: const [],
      );
  if (snapshot.connectionState != ConnectionState.done) return message('Consultando o Catálogo...');
  final error = snapshot.error;
  if (error != null) {
    final display = ErrorDisplay.fromCode(error is ApiException ? error.code : 'FA000', traceId: error is ApiException ? error.traceId : null);
    return message('${display.message} ${display.action} (${display.reference})');
  }
  final items = (snapshot.data!['items'] as List? ?? const []).cast<Map<String, dynamic>>();
  final prices = ((items.isEmpty ? null : items.first['prices']) as List? ?? const []).cast<Map<String, dynamic>>();
  return PdvTable(
    key: const Key('product-info-competitors'),
    layoutKey: 'product.competitors',
    title: 'Preços da concorrência',
    empty: 'Nenhum preço da concorrência no Catálogo para este produto.',
    columns: _competitorColumns,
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
}
