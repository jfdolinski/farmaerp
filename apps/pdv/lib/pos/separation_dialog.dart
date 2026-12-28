import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../core/server_clock.dart';
import '../scan/scan_dialog.dart';
import '../local/local_database.dart' show SaleProduct;
import '../ui/caps.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import 'money.dart';
import 'weight_dialogs.dart' show showWeightDialog;
import 'pos_controller.dart';
import 'reason_field.dart';
import 'remote_release.dart';
import 'pos_dialogs.dart' show ReleaseDialog;
import 'separation_work.dart';
import 'controlled_mark.dart';

/// Separação dos pedidos de canais (Ctrl+S): a lista da loja com o andamento, pegar o pedido,
/// conferir pela leitura (como no caixa), mudar quantidades, concluir, devolver ou cancelar. Só com
/// internet: tudo vem da central. A conferência fica neste terminal até concluir.
Future<void> showSeparationDialog(BuildContext context, PosController controller) => showDialog<void>(
  context: context,
  routeSettings: const RouteSettings(name: 'separacao'),
  builder: (_) => SeparationDialog(controller: controller),
);

const separationStatusLabels = {
  'pending': 'A separar',
  'separating': 'Em separação',
  'awaiting_customer': 'Aguardando o cliente',
  'ready': 'Pronto',
  'rejected': 'Cliente recusou',
};
const _sources = {'flow': 'Flow', 'ifood': 'iFood', 'farmacias_app': 'Farmácias App'};

String _quantity(Object? value) {
  if (value is! num) return '';
  return formatMilli((value * 1000).round());
}

String _time(Object? iso) {
  final value = iso is String ? DateTime.tryParse(iso)?.toLocal() : null;
  if (value == null) return '';
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(value.day)}/${two(value.month)} ${two(value.hour)}:${two(value.minute)}';
}

class SeparationDialog extends StatefulWidget {
  const SeparationDialog({super.key, required this.controller});

  final PosController controller;

  @override
  State<SeparationDialog> createState() => _SeparationDialogState();
}

class _SeparationDialogState extends State<SeparationDialog> {
  final Set<String> _filter = {'pending', 'separating', 'rejected'};
  final _scan = TextEditingController();
  final _scanFocus = FocusNode();

  bool _loading = false;
  String? _error;
  List<Map<String, dynamic>> _rows = const [];
  int? _selected;
  Map<String, dynamic>? _detail;
  String? _message;
  bool _messageIsError = false;
  int? _line;

  /// Trabalho de cada pedido pego neste terminal (some ao fechar a tela).
  final Map<String, SeparationWork> _works = {};

  PosController get _controller => widget.controller;

  /// Ícone de controlado pelo código do produto (cadastro do terminal).
  Widget? _mark(Object? code) {
    final controlledClass = _controller.database.controlledClassByCode(code);
    return controlledClass == null ? null : ControlledMark(controlledClass: controlledClass, size: 16);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _scan.dispose();
    _scanFocus.dispose();
    super.dispose();
  }

  void _say(String? message, {bool error = false}) => setState(() {
    _message = message;
    _messageIsError = error;
  });

  void _fail(String code) {
    final display = ErrorDisplay.fromCode(code);
    _say('${display.message} ${display.action}', error: true);
  }

  /// Log do caixa: o que a separação fez e o que deu errado (sem dados do cliente nem o motivo digitado).
  void _log(String message, Map<String, Object?> fields, {bool warn = false}) {
    final logger = _controller.logger;
    if (logger == null) return;
    final code = _detail?['code'];
    final all = {'quote_code': ?code, ...fields};
    warn ? logger.warn(message, fields: all) : logger.info(message, fields: all);
  }

  bool _opened = false;

  Future<void> _load({String? keep}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final statuses = _filter.join(',');
    final result = await _controller.separationRequest(
      (user) => '?${Uri(queryParameters: {'userId': user, if (statuses.isNotEmpty) 'statuses': statuses}).query}',
    );
    if (!mounted) return;
    if (result.code != null) {
      _log('Lista da separação sem resposta da central', {'error_code': result.code}, warn: true);
    } else if (!_opened) {
      _opened = true;
      _log('Separação aberta', {'orders': ((result.data as List?) ?? const []).length, 'statuses': statuses});
    }
    setState(() {
      _loading = false;
      if (result.code != null) {
        _error = ErrorDisplay.fromCode(result.code!).message;
        _rows = const [];
      } else {
        _rows = ((result.data as List?) ?? const []).cast<Map<String, dynamic>>();
      }
      final index = keep == null ? -1 : _rows.indexWhere((row) => row['id'] == keep);
      _selected = index < 0 ? null : index;
      if (_selected == null) _detail = null;
    });
    if (_selected != null) await _open(_selected!);
  }

  Future<void> _open(int index) async {
    final id = _rows[index]['id'] as String;
    setState(() {
      _selected = index;
      _line = null;
    });
    final result = await _controller.separationRequest((user) => '/$id?${Uri(queryParameters: {'userId': user}).query}');
    if (!mounted) return;
    if (result.code != null) {
      _log('Pedido da separação sem resposta da central', {'quote_code': _rows[index]['code'], 'error_code': result.code}, warn: true);
      return _fail(result.code!);
    }
    final detail = (result.data as Map).cast<String, dynamic>();
    setState(() => _detail = detail);
    if (_mine(detail) && !_works.containsKey(id)) {
      setState(() => _works[id] = SeparationWork.fromDetail(
        detail,
        clock: pdvNow,
        byWeight: (product) => _controller.database.saleProductById(product)?.soldByWeight ?? false,
      ));
    }
    if (_mine(detail)) _scanFocus.requestFocus();
  }

  bool _mine(Map<String, dynamic> detail) => detail['status'] == 'separating' && detail['holder_id'] == _controller.actor?.id;

  SeparationWork? get _work {
    final detail = _detail;
    return detail == null || !_mine(detail) ? null : _works[detail['id']];
  }

  Future<Map<String, Object?>?> _post(String action, [Map<String, Object?> body = const {}, String? done, Map<String, Object?> logged = const {}]) async {
    final detail = _detail;
    if (detail == null) return null;
    final id = detail['id'] as String;
    final result = await _controller.separationRequest((_) => '/$id/$action', body);
    if (!mounted) return null;
    if (result.code != null) {
      _log('Separação: a central recusou a ação', {'action': action, 'error_code': result.code}, warn: true);
      _fail(result.code!);
      return null;
    }
    final answer = result.data is Map ? (result.data as Map).cast<String, Object?>() : const <String, Object?>{};
    switch (action) {
      case 'claim':
        _log(answer['taken_over'] == true ? 'Pedido tomado na separação' : 'Pedido pego para separar', {'taken_over': answer['taken_over'] == true});
      case 'unclaim':
        _log('Pedido devolvido para a lista da separação', const {});
      case 'conclude':
        _log('Separação concluída', {'status': answer['status'], ...logged}, warn: logged['released'] == true);
      case 'cancel':
        _log('Pedido cancelado na separação', const {}, warn: true);
    }
    if (action != 'claim') _works.remove(id);
    _say(done);
    await _load(keep: id);
    return answer;
  }

  void _read() {
    final work = _work;
    final code = _scan.text.trim();
    _scan.clear();
    _scanFocus.requestFocus();
    if (work == null || code.isEmpty) return;
    final product = _controller.database.saleProductByCode(code);
    if (product == null) {
      _log('Leitura recusada na separação', {'error_code': 'FA970'});
      return _fail('FA970');
    }
    if (product.soldByWeight) {
      unawaited(_weigh(product));
      return;
    }
    final error = work.read(product, 1);
    if (error != null) {
      _log('Leitura recusada na separação', {'product_code': product.code, 'error_code': error});
      return _fail(error);
    }
    _say(work.info);
  }

  Future<void> _typedQuantity() async {
    final work = _work;
    if (work == null) return;
    final answer = await showDialog<({int reads, String code})>(context: context, builder: (_) => const _QuantityDialog());
    if (answer == null || !mounted) return;
    final product = _controller.database.saleProductByCode(answer.code);
    if (product == null) return _fail('FA970');
    if (product.soldByWeight) return _weigh(product);
    final error = work.read(product, answer.reads, typed: true);
    if (error != null) {
      _log('Quantidade recusada na separação', {'product_code': product.code, 'reads': answer.reads, 'error_code': error});
      return _fail(error);
    }
    _log('Quantidade conferida à mão na separação', {'product_code': product.code, 'reads': answer.reads});
    _say(work.info);
  }

  /// Produto por peso: quem separa pesa e digita o peso que vai no pedido (vem o que o cliente pediu).
  Future<void> _weigh(SaleProduct product) async {
    final work = _work;
    if (work == null) return;
    final line = work.lines.where((line) => line.productId == product.id).firstOrNull;
    final milli = await showWeightDialog(
      context, product, milli: line == null ? null : line.removed ? line.orderedMilli : line.quantityMilli, changing: line != null,
    );
    if (!mounted) return;
    _scanFocus.requestFocus();
    if (milli == null) return;
    final error = work.weigh(product, milli);
    if (error != null) {
      _log('Peso recusado na separação', {'product_code': product.code, 'error_code': error});
      return _fail(error);
    }
    _log('Peso digitado na separação', {'product_code': product.code, 'weight': milli / 1000});
    _say(work.info);
  }

  void _reset() {
    final work = _work;
    if (work == null) return;
    setState(work.reset);
    _log('Conferência da separação reiniciada', {'items': work.kept.length});
    _say(work.info);
  }

  void _change(SeparationLine line, int milli) {
    final error = _work?.setQuantity(line, milli);
    if (error != null) return _fail(error);
    setState(() {
      if (_line != null && _line! >= (_work?.lines.length ?? 0)) _line = null;
    });
  }

  Future<void> _conclude() async {
    final work = _work;
    if (work == null) return;
    if (work.kept.isEmpty) return _fail('FA718');
    String? releaseUserId;
    int? releaseCode;
    if (!work.complete) {
      final pending = [for (final line in work.kept) if (line.uncheckedMilli > 0) line];
      final released = await showDialog<bool>(
        context: context,
        routeSettings: const RouteSettings(name: 'liberacao'),
        builder: (_) => ReleaseDialog(
          controller: _controller,
          title: 'Concluir sem conferência',
          message: [
            'Estes itens ainda não foram conferidos:',
            for (final line in pending) '• ${line.name} (${line.byWeight ? formatWeight(line.quantityMilli) : 'falta ${formatMilli(line.uncheckedMilli)} de ${formatMilli(line.quantityMilli)}'})',
          ].join('\n'),
          needsSupervisor: true,
          supervisorHint: 'Quem tem "Liberar venda de orçamento sem conferência" digita o código e o PIN.',
          confirmLabel: 'Liberar',
          remote: (
            permission: 'pdv.checkout_release',
            description: releaseSummary(
              'Separação do pedido ${_detail?['code'] ?? ''} sem conferência: '
              '${pending.length == 1 ? '1 item' : '${pending.length} itens'} sem conferir',
            ),
            limitType: null,
            value: null,
          ),
          onConfirm: (code, pin) async {
            final user = await _controller.authorizeCheckoutRelease(code, pin);
            releaseUserId = user?.id;
            releaseCode = user?.code;
            return user != null;
          },
        ),
      );
      if (released != true || releaseUserId == null || !mounted) return;
    }
    final detail = _detail!;
    final answer = await _post(
      'conclude',
      work.payload(releaseUserId: releaseUserId),
      work.changed
          ? 'Pedido ${detail['code']} enviado ao cliente: a alteração espera o aceite no app.'
          : _controller.canLaunchSeparated
          ? 'Pedido ${detail['code']} pronto: indo para a venda.'
          : 'Pedido ${detail['code']} pronto: puxe no caixa pelo "Puxar orçamento".',
      {
        'items': work.kept.length,
        'changed': work.changed,
        'released': releaseUserId != null,
        'supervisor_code': ?releaseCode,
        'pending': work.kept.where((line) => line.uncheckedMilli > 0).length,
      },
    );
    // No caixa, o pedido pronto vai direto para a venda (travado, sem conferir de novo).
    if (answer?['status'] == 'ready' && _controller.canLaunchSeparated && mounted) {
      Navigator.of(context).pop();
      await _controller.loadQuote(detail['code'] as String);
    }
  }

  Future<void> _cancel() async {
    final reason = await showDialog<String>(context: context, routeSettings: const RouteSettings(name: 'cancelar-pedido'), builder: (_) => _CancelDialog(controller: widget.controller));
    if (reason == null || !mounted) return;
    await _post('cancel', {'reason': reason}, 'Pedido ${_detail!['code']} cancelado. A plataforma é avisada.');
  }

  Widget _list() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final entry in separationStatusLabels.entries)
              FilterChip(
                key: Key('separation-filter-${entry.key}'),
                label: Text(entry.value),
                selected: _filter.contains(entry.key),
                onSelected: (on) {
                  setState(() => on ? _filter.add(entry.key) : _filter.remove(entry.key));
                  _load();
                },
              ),
          ],
        ),
        Expanded(
          child: _loading
              ? const Align(alignment: Alignment.topCenter, child: LinearProgressIndicator())
              : _error != null
              ? Text(_error!, key: const Key('separation-error'))
              : PdvTable(
                    fill: true,
                    key: const Key('separation-table'),
                    layoutKey: 'separation.list',
                    title: 'Pedidos',
                    empty: 'Nenhum pedido com este andamento.',
                    columns: const ['Pedido', 'Canal', 'Como', 'Cliente', 'Itens', 'Andamento'],
                    numeric: const {4},
                    rowKeys: [for (final row in _rows) Key('separation-row-${row['id']}')],
                    selected: _selected,
                    onSelect: _open,
                    rows: [
                      for (final row in _rows)
                        [
                          '${row['code']}',
                          _sources[row['source']] ?? '${row['source']}',
                          row['fulfillment'] == 'delivery' ? 'Entrega' : 'Retirada',
                          '${row['customer_name'] ?? ''}',
                          '${row['item_count'] ?? ''}',
                          [
                            separationStatusLabels[row['status']] ?? '${row['status']}',
                            if (row['holder_name'] != null) '(${row['holder_name']})',
                          ].join(' '),
                        ],
                    ],
                  ),
        ),
      ],
    );
  }

  Widget _facts(Map<String, dynamic> detail) {
    final status = detail['status'] as String?;
    final facts = <String>[
      'Pedido ${detail['code']} · ${_sources[detail['source']] ?? detail['source']} ${detail['external_id']} · ${_time(detail['quoted_at'])}',
      [
        separationStatusLabels[status] ?? '$status',
        if (detail['holder_name'] != null) 'com ${detail['holder_name']} desde ${_time(detail['claimed_at'])}',
      ].join(' '),
      detail['fulfillment'] == 'delivery' ? 'Entrega: ${detail['delivery_address'] ?? ''}' : 'Retirada na loja',
      if (detail['prepaid'] == true) 'Já pago no app: só dá para diminuir ou tirar itens.',
      if (detail['contact_name'] != null || detail['contact_phone'] != null)
        'Contato: ${[detail['contact_name'], detail['contact_phone']].whereType<String>().join(', ')}',
      if (detail['customer_note'] != null) 'Obs.: ${detail['customer_note']}',
      if (status == 'rejected') 'O cliente recusou a alteração: ajuste de novo ou cancele o pedido.',
      if (status == 'ready') 'Pronto: puxe no caixa pelo código ${detail['code']}.',
    ];
    return Column(
      key: const Key('separation-facts'),
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [for (final fact in facts) Text(fact, style: const TextStyle(fontSize: 14))],
    );
  }

  Widget _readOnly(Map<String, dynamic> detail) {
    final ordered = (detail['items'] as List? ?? const []).cast<Map<String, dynamic>>();
    final proposal = (detail['proposal'] as List? ?? const []).cast<Map<String, dynamic>>();
    final rows = proposal.isEmpty ? ordered : proposal;
    return PdvTable(
      key: const Key('separation-items'),
      layoutKey: 'separation.items',
      title: proposal.isEmpty ? 'Itens do pedido' : 'Itens separados',
      empty: 'Sem itens.',
      columns: const ['Código', 'Produto', 'Qtd.', 'Total'],
      numeric: const {2, 3},
      // Controlado: só o aviso (a receita é lançada no caixa).
      cellLeading: (row, column) => column != 1 ? null : _mark(rows[row]['product_code']),
      rows: [
        for (final item in rows) ['${item['product_code'] ?? ''}', '${item['name'] ?? ''}', _quantity(item['quantity']), formatCents(((item['total'] as num? ?? 0) * 100).round())],
      ],
    );
  }

  Widget _working(SeparationWork work) {
    final progress = work.progress;
    final selected = _line == null || _line! >= work.lines.length ? null : work.lines[_line!];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: TextField(
                key: const Key('separation-scan'),
                controller: _scan,
                focusNode: _scanFocus,
                autofocus: true,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: 'Código de barras ou código do produto',
                  prefixIcon: ScanIcon(
                    onCode: (code) {
                      _scan.text = code;
                      _read();
                    },
                  ),
                ),
                onSubmitted: (_) => _read(),
              ),
            ),
            Text(
              'Conferido ${formatMilli(progress.checked)} de ${formatMilli(progress.expected)}',
              key: const Key('separation-progress'),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ],
        ),
        PdvTable(
          key: const Key('separation-lines'),
          layoutKey: 'separation.lines',
          title: 'Separação',
          empty: 'Sem itens.',
          columns: const ['Código', 'Produto', 'Pedido', 'Separar', 'Conferido'],
          numeric: const {2, 3, 4},
          rowKeys: [for (final line in work.lines) Key('separation-line-${line.productId}')],
          cellLeading: (row, column) => column != 1 ? null : _mark(work.lines[row].code),
          selected: _line,
          onSelect: (index) => setState(() => _line = index),
          rows: [
            for (final line in work.lines)
              [
                '${line.code ?? ''}',
                line.added ? '${line.name} (novo)' : line.removed ? '${line.name} (tirado)' : line.name,
                formatQuantity(line.orderedMilli, byWeight: line.byWeight),
                formatQuantity(line.quantityMilli, byWeight: line.byWeight),
                line.removed ? '' : line.uncheckedMilli == 0 ? 'ok' : formatQuantity(line.checkedMilli, byWeight: line.byWeight),
              ],
          ],
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (selected != null && selected.byWeight)
              OutlinedButton.icon(
                key: const Key('separation-weight'),
                onPressed: () {
                  final product = _controller.database.saleProductById(selected.productId);
                  if (product != null) unawaited(_weigh(product));
                },
                icon: const Icon(Icons.scale_outlined),
                label: const Text('Alterar peso'),
              ),
            OutlinedButton.icon(
              key: const Key('separation-less'),
              onPressed: selected == null || selected.byWeight || selected.quantityMilli < 1000 ? null : () => _change(selected, selected.quantityMilli - 1000),
              icon: const Icon(Icons.remove),
              label: const Text('Menos um'),
            ),
            OutlinedButton.icon(
              key: const Key('separation-more'),
              onPressed: selected == null || selected.byWeight ? null : () => _change(selected, selected.quantityMilli + 1000),
              icon: const Icon(Icons.add),
              label: const Text('Mais um'),
            ),
            OutlinedButton.icon(
              key: const Key('separation-remove'),
              onPressed: selected == null || selected.removed ? null : () => _change(selected, 0),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Tirar o item'),
            ),
            OutlinedButton.icon(
              key: const Key('separation-quantity'),
              onPressed: _typedQuantity,
              icon: const Icon(Icons.pin_outlined),
              label: const Text('Quantidade (Ctrl+Q)'),
            ),
            OutlinedButton.icon(
              key: const Key('separation-reset'),
              onPressed: _reset,
              icon: const Icon(Icons.restart_alt),
              label: const Text('Reiniciar (Ctrl+R)'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _detailPanel() {
    final detail = _detail;
    if (detail == null) {
      return const Center(child: Text('Clique num pedido para ver e separar.', style: TextStyle(color: PdvColors.inkSoft)));
    }
    final work = _work;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [_facts(detail), if (work != null) _working(work) else _readOnly(detail)],
      ),
    );
  }

  List<Widget> _actions() {
    final detail = _detail;
    if (detail == null) return const [KeysHint()];
    final status = detail['status'] as String?;
    final work = _work;
    return [
      const KeysHint(),
      if (status == 'pending' || status == 'rejected')
        FilledButton.icon(
          key: const Key('separation-claim'),
          onPressed: () => _post('claim', {'takeOver': false}, 'Pedido ${detail['code']} com você: confira os itens pela leitura.'),
          icon: const Icon(Icons.inventory_2_outlined),
          label: const Text('Separar'),
        ),
      if (status == 'separating' && work == null)
        OutlinedButton.icon(
          key: const Key('separation-take'),
          onPressed: () => _post('claim', {'takeOver': true}, 'Você tomou o pedido ${detail['code']}: a conferência recomeça aqui.'),
          icon: const Icon(Icons.swap_horiz),
          label: const Text('Tomar o pedido'),
        ),
      if (status != 'ready' && status != 'awaiting_customer')
        OutlinedButton.icon(
          key: const Key('separation-cancel'),
          onPressed: status == 'separating' && work == null ? null : _cancel,
          icon: const Icon(Icons.block),
          label: const Text('Cancelar pedido'),
        ),
      if (work != null) ...[
        OutlinedButton.icon(
          key: const Key('separation-unclaim'),
          onPressed: () => _post('unclaim', const {}, 'Pedido ${detail['code']} devolvido para a lista.'),
          icon: const Icon(Icons.undo),
          label: const Text('Devolver para a lista'),
        ),
        FilledButton.icon(
          key: const Key('separation-conclude'),
          onPressed: _conclude,
          icon: const Icon(Icons.task_alt),
          label: Text(work.changed ? 'Concluir e enviar ao cliente' : 'Concluir'),
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyQ, control: true): _typedQuantity,
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): _reset,
      },
      child: PdvWindow(
        key: const Key('separation-dialog'),
        title: 'Separação de pedidos',
        subtitle: 'Pedidos dos aplicativos desta loja. Precisa de internet: os dados vêm da central.',
        tags: [if (_error == null && !_loading) _rows.length == 1 ? '1 pedido' : '${_rows.length} pedidos'],
        closeKey: const Key('separation-close'),
        scroll: false,
        // O aviso fica em cima (no rodapé, com vários botões, a linha ficaria estreita demais).
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            if (_message != null)
              Text(
                _message!,
                key: const Key('separation-message'),
                style: TextStyle(color: _messageIsError ? Theme.of(context).colorScheme.error : null, fontWeight: FontWeight.bold),
              ),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 14,
                children: [
                  SizedBox(width: 560, child: _list()),
                  const VerticalDivider(width: 1),
                  Expanded(child: _detailPanel()),
                ],
              ),
            ),
          ],
        ),
        actions: _actions(),
      ),
    );
  }
}

/// Quantidade grande na separação: quantas leituras o código vale e o código.
class _QuantityDialog extends StatefulWidget {
  const _QuantityDialog();

  @override
  State<_QuantityDialog> createState() => _QuantityDialogState();
}

class _QuantityDialogState extends State<_QuantityDialog> {
  final _reads = TextEditingController();
  final _code = TextEditingController();
  final _codeFocus = FocusNode();

  @override
  void dispose() {
    _reads.dispose();
    _code.dispose();
    _codeFocus.dispose();
    super.dispose();
  }

  void _confirm() {
    final reads = int.tryParse(_reads.text.trim()) ?? 0;
    if (reads <= 0 || _code.text.trim().isEmpty) return;
    Navigator.of(context).pop((reads: reads, code: _code.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    return PdvWindow(
      key: const Key('separation-quantity-dialog'),
      title: 'Conferir quantidade',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Informe quantas unidades e leia o código uma vez. Fica registrado no histórico do pedido.'),
          TextField(
            key: const Key('separation-quantity-reads'),
            controller: _reads,
            autofocus: true,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(5)],
            decoration: const InputDecoration(labelText: 'Quantidade'),
            onSubmitted: (_) => _codeFocus.requestFocus(),
          ),
          TextField(
            key: const Key('separation-quantity-code'),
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
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Voltar')),
        FilledButton(key: const Key('separation-quantity-confirm'), onPressed: _confirm, child: const Text('Conferir')),
      ],
    );
  }
}

/// Motivo do cancelamento do pedido (vai para a plataforma e pode ser mostrado ao cliente).
class _CancelDialog extends StatefulWidget {
  const _CancelDialog({required this.controller});

  final PosController controller;

  @override
  State<_CancelDialog> createState() => _CancelDialogState();
}

class _CancelDialogState extends State<_CancelDialog> {
  final _reason = TextEditingController();

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  void _confirm() {
    final reason = _reason.text.trim();
    if (reason.length < 3) return;
    Navigator.of(context).pop(reason);
  }

  @override
  Widget build(BuildContext context) {
    return PdvWindow(
      key: const Key('separation-cancel-dialog'),
      title: 'Cancelar pedido',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('O pedido é cancelado e a plataforma é avisada. O motivo pode aparecer para o cliente.'),
          ReasonField(
            pos: widget.controller,
            place: 'separation.cancel',
            fieldKey: const Key('separation-cancel-reason'),
            controller: _reason,
            autofocus: true,
            minLength: 3,
            label: 'Motivo (por exemplo, produto em falta)',
            onSubmitted: (_) => _confirm(),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Voltar')),
        FilledButton(key: const Key('separation-cancel-confirm'), onPressed: _confirm, child: const Text('Cancelar pedido')),
      ],
    );
  }
}
