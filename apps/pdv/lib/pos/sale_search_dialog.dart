import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../core/server_clock.dart';
import '../ui/caps.dart';
import '../ui/date_field.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import 'cart.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart';
import 'controlled_mark.dart';

/// Consulta de vendas (Ctrl+H): as vendas e os orçamentos da loja (ou de todas as lojas em que a
/// pessoa consulta) num período, com filtro de tipo e de situação. Clicar na venda mostra o detalhe
/// embaixo: os itens e, ao lado, a tabela com os lotes de todos os itens (clicar no item marca o lote
/// dele). Os dados da venda ficam no rodapé. Venda deste caixa pode ser cancelada (até 30 minutos a
/// NFC-e, com supervisor); fora disso o botão fica apagado e o rodapé diz o porquê. Qualquer venda
/// com nota autorizada reimprime (a nota vem da central quando não é deste caixa), e qualquer venda
/// finalizada imprime o cupom de conferência. Só com internet: tudo vem da central.
Future<void> showSaleSearchDialog(BuildContext context, PosController controller) => showDialog<void>(
  context: context,
  routeSettings: const RouteSettings(name: 'pesquisa-vendas'),
  builder: (_) => SaleSearchDialog(controller: controller),
);

const saleTypeLabels = {'nfce': 'NFC-e', 'nfe': 'NF-e', 'quote': 'Orçamento'};
const saleStatusFilters = {'authorized': 'Autorizada', 'canceled': 'Cancelada', 'returned': 'Devolvida'};

/// Situação mostrada na consulta (venda ou orçamento).
String saleStatusLabel(String kind, String? status) {
  if (kind == 'quote') {
    return switch (status) {
      'open' => 'Aberto',
      'converted' => 'Virou venda',
      'replaced' => 'Substituído',
      'expired' => 'Vencido',
      'cancelled' => 'Cancelado',
      _ => status ?? '',
    };
  }
  return switch (status) {
    'authorized' => 'Autorizada',
    'canceled' => 'Cancelada',
    'returned' => 'Devolvida',
    'pending' => 'Nota pendente',
    'rejected' => 'Nota recusada',
    'contingency' => 'Em contingência',
    _ => status ?? '',
  };
}

/// Comprovante sem confirmação de que saiu, em palavras; null quando não há problema (ou registro).
String? salePrintProblem(Object? outcome) => switch (outcome) {
  'stuck' => 'parado na fila da impressora',
  'removed' => 'tirado da fila sem imprimir',
  'failed' => 'não foi aceito pela impressora',
  'pdf_fallback' => 'ficou em PDF, sem sair no papel',
  'unconfirmed' => 'sem confirmação da impressora',
  _ => null,
};

/// "Hora" digitada como hhmm ou hh:mm. Null quando não é uma hora.
({int hour, int minute})? parseTime(String text) {
  final match = RegExp(r'^(\d{1,2}):?(\d{2})$').firstMatch(text.trim());
  if (match == null) return null;
  final hour = int.parse(match[1]!), minute = int.parse(match[2]!);
  if (hour > 23 || minute > 59) return null;
  return (hour: hour, minute: minute);
}

String _two(int value) => value.toString().padLeft(2, '0');
String _time(DateTime value) => '${_two(value.hour)}:${_two(value.minute)}';
String _dateTime(Object? iso) {
  final value = iso is String ? DateTime.tryParse(iso)?.toLocal() : null;
  return value == null ? '' : '${brDate(value)} ${_time(value)}';
}

String _day(Object? iso) {
  final value = iso is String ? DateTime.tryParse(iso) : null;
  return value == null ? '' : brDate(value);
}

int _cents(Object? value) => value is num ? (value * 100).round() : 0;
String _money(Object? value) => formatCents(_cents(value));

String _quantity(Object? value) {
  if (value is! num) return '';
  final text = value == value.roundToDouble() ? value.toInt().toString() : value.toStringAsFixed(3).replaceFirst(RegExp(r'0+$'), '');
  return text.replaceAll('.', ',');
}

String _method(Object? code) => PaymentMethod.values.where((m) => m.code == code).map((m) => m.label).firstOrNull ?? '$code';

String _note(Map<String, dynamic> row) {
  final number = row['number'];
  if (number == null) return '';
  return '${row['series']}/$number${row['simulated'] == true ? ' (simulada)' : ''}';
}

class SaleSearchDialog extends StatefulWidget {
  const SaleSearchDialog({super.key, required this.controller, this.now});

  final PosController controller;

  /// Relógio da tela (testes). O período abre em hoje, das 00:00 até agora.
  final DateTime Function()? now;

  @override
  State<SaleSearchDialog> createState() => _SaleSearchDialogState();
}

class _SaleSearchDialogState extends State<SaleSearchDialog> {
  final _fromDate = TextEditingController();
  final _fromTime = TextEditingController();
  final _toDate = TextEditingController();
  final _toTime = TextEditingController();
  final Set<String> _types = {};
  final Set<String> _statuses = {};

  /// Todas as lojas em que a pessoa consulta vendas (não só a deste caixa).
  bool _allBranches = false;

  bool _loading = false;
  String? _error;
  List<Map<String, dynamic>> _rows = const [];
  bool _truncated = false;
  bool _searched = false;

  int? _selected;
  Map<String, dynamic>? _detail;
  bool _detailLoading = false;
  String? _detailError;
  int? _item;
  String? _done;

  PosController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    final now = (widget.now ?? pdvNow)();
    _fromDate.text = brDate(now);
    _fromTime.text = '00:00';
    _toDate.text = brDate(now);
    _toTime.text = _time(now);
    _search();
  }

  @override
  void dispose() {
    for (final field in [_fromDate, _fromTime, _toDate, _toTime]) {
      field.dispose();
    }
    super.dispose();
  }

  DateTime? _instant(TextEditingController date, TextEditingController time, {required bool end}) {
    final day = parseBrDate(date.text);
    final clock = parseTime(time.text);
    if (day == null || clock == null) return null;
    // O fim inclui o minuto digitado inteiro.
    return DateTime(day.year, day.month, day.day, clock.hour, clock.minute).add(end ? const Duration(minutes: 1) : Duration.zero);
  }

  String _message(String code) {
    final display = ErrorDisplay.fromCode(code);
    return '${display.message} ${display.action}';
  }

  Future<void> _search() async {
    final from = _instant(_fromDate, _fromTime, end: false);
    final to = _instant(_toDate, _toTime, end: true);
    if (from == null || to == null || !to.isAfter(from) || to.difference(from) > const Duration(days: 31)) {
      setState(() => _error = _message('FA709'));
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _done = null;
    });
    final result = await _controller.loadSaleSearch({
      'from': from.toUtc().toIso8601String(),
      'to': to.toUtc().toIso8601String(),
      if (_types.isNotEmpty) 'types': _types.join(','),
      if (_statuses.isNotEmpty) 'statuses': _statuses.join(','),
      if (_allBranches) 'allBranches': '1',
    });
    if (!mounted) return;
    final data = result.data;
    setState(() {
      _loading = false;
      _searched = true;
      _error = result.code == null ? null : _message(result.code!);
      _rows = data == null ? const [] : (data['rows'] as List? ?? const []).cast<Map<String, dynamic>>();
      _truncated = data?['truncated'] == true;
      _selected = null;
      _detail = null;
      _detailError = null;
      _item = null;
    });
  }

  Future<void> _open(int index) async {
    final row = _rows[index];
    setState(() {
      _selected = index;
      _detail = null;
      _detailError = null;
      _detailLoading = true;
      _item = null;
      _done = null;
    });
    final result = await _controller.loadSaleDetail(row['kind'] as String, row['id'] as String);
    if (!mounted || _selected != index) return;
    setState(() {
      _detailLoading = false;
      _detail = result.data;
      _detailError = result.code == null ? null : _message(result.code!);
      final items = (result.data?['items'] as List? ?? const []);
      _item = items.isEmpty ? null : 0;
    });
  }

  Future<void> _cancel(Map<String, dynamic> detail) async {
    final done = await showCancelSaleDialog(context, _controller, saleId: detail['id'] as String, saleCode: detail['code'] as String);
    if (!mounted || !done) return;
    final message = _controller.info;
    final index = _selected;
    await _search();
    if (!mounted) return;
    setState(() => _done = message);
    final again = index == null ? -1 : _rows.indexWhere((r) => r['id'] == detail['id']);
    if (again >= 0) await _open(again);
    if (mounted) setState(() => _done = message);
  }

  Future<void> _reprint(Map<String, dynamic> detail) async {
    final ok = await _controller.reprintSale(detail['id'] as String, detail['code'] as String);
    if (!mounted) return;
    setState(() => _done = ok ? 'Comprovante da venda ${detail['code']} enviado à impressora.' : _failure());
  }

  Future<void> _checkCoupon(Map<String, dynamic> detail) async {
    final ok = await _controller.printCheckCoupon(detail['id'] as String, detail['code'] as String);
    if (!mounted) return;
    setState(() => _done = ok ? 'Cupom de conferência da venda ${detail['code']} enviado à impressora.' : _failure());
  }

  /// O aviso de quando não imprimiu, na própria tela da consulta.
  String? _failure() {
    final notice = _controller.notice;
    return notice == null ? null : '${notice.message} ${notice.action}';
  }

  Widget _chips(String label, Map<String, String> options, Set<String> chosen, String keyPrefix) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        Text(label, style: const TextStyle(color: PdvColors.inkSoft)),
        for (final option in options.entries)
          FilterChip(
            key: Key('$keyPrefix-${option.key}'),
            label: Text(option.value),
            selected: chosen.contains(option.key),
            onSelected: (on) => setState(() => on ? chosen.add(option.key) : chosen.remove(option.key)),
          ),
      ],
    );
  }

  Widget _field(TextEditingController controller, String label, Key key, {bool date = true}) {
    return SizedBox(
      width: date ? 170 : 90,
      child: date
          ? DateField(key: key, controller: controller, label: label)
          : TextField(
              key: key,
              controller: controller,
              keyboardType: TextInputType.datetime,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[\d:]')), LengthLimitingTextInputFormatter(5)],
              decoration: InputDecoration(labelText: label),
              onSubmitted: (_) => _search(),
            ),
    );
  }

  Widget _filters() {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.enter): _search},
      // Filtros na mesma letra da tabela de vendas embaixo.
      child: PdvTableFilters(
        child: Wrap(
          spacing: 16,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [_field(_fromDate, 'De', const Key('sales-from-date')), _field(_fromTime, 'Hora', const Key('sales-from-time'), date: false)],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [_field(_toDate, 'Até', const Key('sales-to-date')), _field(_toTime, 'Hora', const Key('sales-to-time'), date: false)],
            ),
            _chips('Tipo', saleTypeLabels, _types, 'sales-type'),
            _chips('Situação', saleStatusFilters, _statuses, 'sales-status'),
            FilterChip(
              key: const Key('sales-all-branches'),
              label: const Text('Todas as lojas'),
              selected: _allBranches,
              onSelected: (on) => setState(() => _allBranches = on),
            ),
            FilledButton.icon(
              key: const Key('sales-search'),
              onPressed: _loading ? null : _search,
              icon: const Icon(Icons.search),
              label: const Text('Buscar'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list() {
    if (_loading) return const Align(alignment: Alignment.topCenter, child: LinearProgressIndicator());
    if (_error != null) return Text(_error!, key: const Key('sales-error'), style: const TextStyle(fontSize: 16));
    return PdvTable(
      fill: true,
        key: const Key('sales-table'),
        layoutKey: 'sales.list',
        title: _truncated ? 'Vendas (as ${_rows.length} mais recentes; diminua o período para ver as outras)' : 'Vendas',
        empty: _searched ? 'Nenhuma venda nem orçamento com estes filtros.' : 'Escolha os filtros e busque.',
        columns: const ['Código', 'Data e hora', 'Tipo', 'Nota', 'Cliente', 'Vendedor', 'Operador', 'Pagamento', 'Total', 'Situação', 'Caixa'],
        numeric: const {8},
        rowKeys: [for (final row in _rows) Key('sales-row-${row['id']}')],
        // Comprovante não confirmado: o alerta antes do código.
        cellLeading: (row, column) => column != 0 || salePrintProblem(_rows[row]['print_outcome']) == null
            ? null
            : Tooltip(
                message: 'Comprovante ${salePrintProblem(_rows[row]['print_outcome'])}. Use Reimprimir.',
                child: Icon(
                  Icons.print_disabled_outlined,
                  key: Key('sales-print-${_rows[row]['id']}'),
                  size: 18,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
        selected: _selected,
        onSelect: _open,
        rows: [
          for (final row in _rows)
            [
              '${row['code'] ?? ''}',
              _dateTime(row['at']),
              saleTypeLabels[row['type']] ?? '',
              _note(row),
              '${row['customer_name'] ?? ''}',
              '${row['seller_name'] ?? ''}',
              '${row['operator_name'] ?? ''}',
              (row['payments'] as List? ?? const []).map(_method).join(', '),
              _money(row['total']),
              saleStatusLabel(row['kind'] as String, row['status'] as String?),
              row['mine'] == true
                  ? 'Este caixa'
                  : row['here'] == false
                  ? '${row['branch'] ?? ''} · ${row['terminal'] ?? ''}'
                  : '${row['terminal'] ?? ''}',
            ],
        ],
    );
  }

  /// Os dados da venda, em linhas curtas, para o rodapé da tela.
  List<String> _facts(Map<String, dynamic> detail) {
    final payments = (detail['payments'] as List? ?? const []).cast<Map<String, dynamic>>();
    final returns = (detail['returns'] as List? ?? const []).cast<Map<String, dynamic>>();
    final document = detail['document'] as Map<String, dynamic>?;
    final quote = detail['kind'] == 'quote';
    return [
      '${quote ? 'Orçamento' : 'Venda'} ${detail['code']} · ${_dateTime(detail['at'])} · ${saleStatusLabel(detail['kind'] as String, detail['status'] as String?)}'
          '${detail['here'] == false ? ' · loja ${detail['branch'] ?? ''}' : ''}',
      'Subtotal ${_money(detail['subtotal'])} · desconto ${_money(detail['discount_total'])} · total ${_money(detail['total'])}',
      if (payments.isNotEmpty)
        'Pagamento: ${payments.map((p) => '${_method(p['method'])} ${_money(p['amount'])}${_cents(p['change']) > 0 ? ' (troco ${_money(p['change'])})' : ''}').join(', ')}',
      if (document != null)
        '${document['model'] == '55' ? 'NF-e' : 'NFC-e'} ${document['series']}/${document['number']}'
            '${document['simulated'] == true ? ' (simulada, não enviada à Sefaz)' : ''} · chave ${document['access_key']}'
            '${document['protocol'] == null ? '' : ' · protocolo ${document['protocol']}'}',
      if (_selected case final index? when salePrintProblem(_rows[index]['print_outcome']) != null)
        'Comprovante ${salePrintProblem(_rows[index]['print_outcome'])}',
      if (detail['cancel_reason'] != null) 'Cancelada em ${_dateTime(detail['canceled_at'])}: ${detail['cancel_reason']}',
      if (returns.isNotEmpty) 'Devoluções: ${returns.map((r) => '${r['code']} em ${_dateTime(r['at'])} (${_money(r['total'])})').join(', ')}',
      if (quote && detail['expires_at'] != null) 'Vale até ${_dateTime(detail['expires_at'])}',
      if (quote && detail['converted_sale_code'] != null) 'Virou a venda ${detail['converted_sale_code']}',
    ];
  }

  Widget _detailPanel() {
    if (_selected == null) {
      return const Center(
        child: Text('Clique numa venda para ver o detalhe.', style: TextStyle(color: PdvColors.inkSoft)),
      );
    }
    if (_detailLoading) return const Align(alignment: Alignment.topCenter, child: LinearProgressIndicator());
    if (_detailError != null) return Text(_detailError!, key: const Key('sales-detail-error'));
    final detail = _detail;
    if (detail == null) return const SizedBox.shrink();
    final items = (detail['items'] as List? ?? const []).cast<Map<String, dynamic>>();
    final item = _item == null || _item! >= items.length ? null : items[_item!];
    final quote = detail['kind'] == 'quote';
    // Os lotes de todos os itens numa tabela, na ordem dos itens; o do item clicado fica marcado.
    final lots = [
      for (final i in items)
        for (final b in (i['batches'] as List? ?? const []).cast<Map<String, dynamic>>()) (item: i, batch: b),
    ];
    final marked = item == null ? -1 : lots.indexWhere((lot) => identical(lot.item, item));
    // Itens à esquerda e os lotes à direita, em tabela: a altura fica para as tabelas.
    return Row(
      key: const Key('sales-detail'),
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        Expanded(
          flex: 3,
          child: PdvTable(
            fill: true,
              key: const Key('sales-items'),
              layoutKey: 'sales.items',
              title: 'Itens',
              empty: 'Sem itens.',
              columns: ['Item', 'Código', 'Produto', 'Qtd.', 'Preço', 'Desconto', 'Total', if (!quote) 'Devolvido'],
              numeric: const {3, 4, 5, 6, 7},
              rowKeys: [for (final i in items) Key('sales-item-${i['line']}')],
              // Controlado: o ícone antes do nome do produto.
              cellLeading: (row, column) => column != 2
                  ? null
                  : ControlledMark.forSoldItem(
                      _controller.database.controlledClassByCode(items[row]['product_code']),
                      sale: !quote,
                      hasBatch: (items[row]['batches'] as List? ?? const []).isNotEmpty,
                      key: Key('sales-item-controlled-${items[row]['line']}'),
                    ),
              selected: _item,
              onSelect: (index) => setState(() => _item = index),
              rows: [
                for (final i in items)
                  [
                    '${i['line']}',
                    '${i['product_code'] ?? ''}',
                    '${i['product_name'] ?? ''}',
                    _quantity(i['quantity']),
                    _money(i['unit_price']),
                    _money(i['discount']),
                    _money(i['total']),
                    if (!quote) _quantity(i['returned_quantity']),
                  ],
              ],
          ),
        ),
        Expanded(
          flex: 2,
          child: PdvTable(
            fill: true,
            key: const Key('sales-batches'),
            layoutKey: 'sales.lots',
            title: lots.isEmpty ? 'Lotes' : 'Lotes (${lots.length})',
            empty: 'Nenhum item desta venda tem lote.',
            columns: const ['Item', 'Produto', 'Lote', 'Validade', 'Registro MS', 'Qtd.'],
            numeric: const {0, 5},
            rowKeys: [for (final lot in lots) Key('sales-batch-${lot.batch['batch_number']}')],
            selected: marked < 0 ? null : marked,
            onSelect: (index) => setState(() => _item = items.indexOf(lots[index].item)),
            rows: [
              for (final lot in lots)
                [
                  '${lot.item['line']}',
                  '${lot.item['product_name'] ?? ''}',
                  '${lot.batch['batch_number'] ?? ''}',
                  _day(lot.batch['expires_on']),
                  '${lot.batch['ms_registration'] ?? ''}',
                  _quantity(lot.batch['quantity']),
                ],
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    // Venda (não orçamento): o botão de cancelar aparece sempre; sem poder, apagado e com o porquê.
    final sale = detail != null && !_detailLoading && detail['kind'] == 'sale' && detail['status'] != 'canceled';
    final blocked = sale ? _controller.cancelBlockReason(detail['id'] as String, mine: detail['mine'] == true) : null;
    final cancelable = sale && blocked == null;
    // Reimprime venda de qualquer caixa ou loja com a nota autorizada (ou em contingência): a nota
    // deste caixa sai daqui; a dos outros vem da central. Devolvida também (a nota continua valendo).
    final document = sale ? detail['document'] as Map<String, dynamic>? : null;
    final local = sale ? _controller.database.nfceOfSale(detail['id'] as String) : null;
    final printable = sale && !_controller.quoteMode &&
        ((local != null && local.printable) || const {'authorized', 'contingency'}.contains(document?['status']));
    final facts = detail == null || _detailLoading ? const <String>[] : _facts(detail);
    final footer = [...facts, if (blocked != null) 'Cancelar: $blocked'];
    return PdvWindow(
      key: const Key('sales-dialog'),
      title: 'Consulta de vendas',
      subtitle: 'Vendas e orçamentos desta loja (ou de todas as lojas). Precisa de internet: os dados vêm da central.',
      tags: [if (_searched && _error == null) _rows.length == 1 ? '1 encontrada' : '${_rows.length} encontradas'],
      closeKey: const Key('sales-close'),
      scroll: false,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 14,
        children: [
          _filters(),
          Expanded(child: _list()),
          const Divider(height: 1),
          Expanded(child: _detailPanel()),
        ],
      ),
      // Os dados da venda e o aviso da ação ficam no rodapé.
      status: _done == null && footer.isEmpty
          ? null
          : Column(
              key: const Key('sales-facts'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                if (_done != null)
                  Text(
                    _done!,
                    key: const Key('sales-done'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                for (final line in footer)
                  Text(
                    line,
                    key: line.startsWith('Cancelar: ') ? const Key('sales-cancel-reason') : null,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: PdvColors.inkSoft),
                  ),
              ],
            ),
      actions: [
        const KeysHint(enter: 'busca'),
        if (printable)
          OutlinedButton.icon(
            key: const Key('sales-reprint'),
            onPressed: _controller.busy ? null : () => _reprint(detail),
            icon: const Icon(Icons.print_outlined),
            label: const Text('Reimprimir'),
          ),
        if (sale)
          Tooltip(
            message: 'Cupom com os códigos de barras do vendedor, do CPF na nota e dos produtos, para passar numa venda nova.',
            child: OutlinedButton.icon(
              key: const Key('sales-check-coupon'),
              onPressed: _controller.busy ? null : () => _checkCoupon(detail),
              icon: const Icon(Icons.qr_code_2),
              label: const Text('Cupom de conferência'),
            ),
          ),
        if (sale)
          Tooltip(
            message: blocked ?? 'Cancelar a venda e a nota (com supervisor e motivo).',
            child: FilledButton.icon(
              key: const Key('sales-cancel'),
              onPressed: !cancelable || _controller.busy ? null : () => _cancel(detail),
              icon: const Icon(Icons.undo),
              label: const Text('Cancelar venda'),
            ),
          ),
      ],
    );
  }
}
