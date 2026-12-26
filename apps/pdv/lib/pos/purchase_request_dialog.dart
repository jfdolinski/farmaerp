import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../local/local_database.dart';
import '../scan/scan_dialog.dart';
import '../ui/caps.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_window.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart';
import 'controlled_mark.dart';

/// Situação da anotação ou da encomenda, como a loja lê.
String purchaseRequestStatusText(Map<String, dynamic> request) => switch (request['status']) {
  'open' => 'Aguardando compra',
  'ordered' => request['orderNumber'] == null ? 'Pedido feito' : 'Pedido feito (nº ${request['orderNumber']})',
  'arrived' => 'Chegou',
  'delivered' => 'Entregue ao cliente',
  'dismissed' => 'Dispensada',
  _ => '${request['status'] ?? ''}',
};

/// Uma linha da lista: tipo, situação, quantidade, cliente, quem lançou e o dia.
String purchaseRequestSummary(Map<String, dynamic> request) {
  final order = request['kind'] == 'customer_order';
  final created = DateTime.tryParse('${request['createdAt'] ?? ''}')?.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return [
    order ? 'Encomenda' : 'Anotação',
    purchaseRequestStatusText(request),
    if (order && request['quantity'] != null) 'Quantidade ${formatMilli(((request['quantity'] as num) * 1000).round())}',
    if (order && request['customerName'] != null) 'Cliente ${request['customerName']}',
    if (request['stock'] != null) 'Estoque ${formatMilli(((request['stock'] as num) * 1000).round().clamp(0, 1 << 40))}',
    if (request['requestedBy'] != null) 'Por ${request['requestedBy']}',
    if (created != null) '${two(created.day)}/${two(created.month)}',
  ].join(' · ');
}

/// Anotações e encomendas (Ctrl+N): lança a anotação de compra (o produto que a loja percebeu que
/// precisa ter) ou a encomenda do cliente da venda, e mostra as pendentes da loja. O lançamento vai
/// para a fila de envio e funciona sem internet; a lista das pendentes e a entrega precisam de internet.
/// [product] abre a janela com o produto já escolhido.
Future<void> showPurchaseRequestDialog(BuildContext context, PosController controller, {SaleProduct? product}) =>
    showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'anotacoes'), builder: (_) => _PurchaseRequestDialog(controller: controller, product: product));

class _PurchaseRequestDialog extends StatefulWidget {
  const _PurchaseRequestDialog({required this.controller, this.product});

  final PosController controller;
  final SaleProduct? product;

  @override
  State<_PurchaseRequestDialog> createState() => _PurchaseRequestDialogState();
}

class _PurchaseRequestDialogState extends State<_PurchaseRequestDialog> {
  final _search = TextEditingController();
  final _quantity = TextEditingController();
  final _note = TextEditingController();
  final _searchFocus = FocusNode();
  final _quantityFocus = FocusNode();
  final _noteFocus = FocusNode();

  bool _order = false;
  SaleProduct? _product;
  List<SaleProduct> _results = const [];
  int _highlight = -1;
  bool _tried = false;
  String? _error;
  String? _done;

  Map<String, dynamic>? _data;
  String? _listError;
  bool _loading = true;
  String? _delivering;

  PosController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _product = widget.product;
    _load();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusNext());
  }

  @override
  void dispose() {
    for (final field in [_search, _quantity, _note]) {
      field.dispose();
    }
    for (final node in [_searchFocus, _quantityFocus, _noteFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  String _message(String code) {
    final display = ErrorDisplay.fromCode(code);
    return '${display.message} ${display.action} (${display.reference})';
  }

  /// O próximo campo a preencher: o produto, depois a quantidade (encomenda), depois o recado.
  void _focusNext() {
    if (!mounted) return;
    if (_product == null) {
      _searchFocus.requestFocus();
    } else if (_order && _quantity.text.trim().isEmpty) {
      _quantityFocus.requestFocus();
    } else {
      _noteFocus.requestFocus();
    }
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final result = await _controller.loadPurchaseRequests();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _data = result.data;
      _listError = result.code == null ? null : _message(result.code!);
    });
  }

  void _setKind(bool order) {
    setState(() {
      _order = order;
      _error = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusNext());
  }

  void _onSearch(String text) {
    final value = text.trim();
    setState(() {
      // Código de barras ou código do produto: só no Enter.
      _results = RegExp(r'^\d+$').hasMatch(value) || value.replaceAll(RegExp(r'\s'), '').length < 3
          ? const []
          : _controller.database.searchSaleProducts(value, limit: 8);
      _highlight = _results.isEmpty ? -1 : 0;
    });
  }

  void _pick(SaleProduct product) {
    setState(() {
      _product = product;
      _results = const [];
      _highlight = -1;
      _search.clear();
      _error = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusNext());
  }

  void _submitSearch() {
    final value = _search.text.trim();
    if (_highlight >= 0 && _highlight < _results.length) {
      _pick(_results[_highlight]);
      return;
    }
    final found = RegExp(r'^\d+$').hasMatch(value) ? _controller.database.saleProductByCode(value) : null;
    if (found != null) {
      _pick(found);
    } else if (value.isNotEmpty) {
      setState(() => _error = _message('FA970'));
    }
  }

  Future<void> _identifyCustomer() async {
    if (_controller.cart.locked) return;
    await showCustomerDialog(context, _controller);
    if (!mounted) return;
    setState(() => _error = null);
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusNext());
  }

  int? get _quantityMilli => parseMilli(_quantity.text);

  void _launch() {
    final product = _product;
    setState(() {
      _tried = true;
      _done = null;
      _error = null;
    });
    if (product == null) {
      _searchFocus.requestFocus();
      return;
    }
    if (_order && _quantityMilli == null) {
      _quantityFocus.requestFocus();
      return;
    }
    final code = _controller.launchPurchaseRequest(product: product, customerOrder: _order, quantityMilli: _order ? _quantityMilli : null, note: _note.text);
    if (code != null) {
      setState(() => _error = _message(code));
      return;
    }
    setState(() {
      _done = '${_order ? 'Encomenda lançada' : 'Anotação lançada'}: ${product.name}. O comprador vê na sugestão de compra.';
      _product = null;
      _tried = false;
      _quantity.clear();
      _note.clear();
    });
    _searchFocus.requestFocus();
    _load();
  }

  Future<void> _deliver(Map<String, dynamic> request) async {
    setState(() {
      _delivering = request['id'] as String;
      _error = null;
      _done = null;
    });
    final code = await _controller.deliverRequest(request['id'] as String);
    if (!mounted) return;
    setState(() {
      _delivering = null;
      if (code == null) {
        _done = 'Encomenda entregue ao cliente: ${request['name']}.';
      } else {
        _error = _message(code);
      }
    });
    await _load();
  }

  Widget _productField() {
    final product = _product;
    if (product != null) {
      return InputDecorator(
        decoration: const InputDecoration(labelText: 'Produto'),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '${product.code} · ${product.name} · Estoque ${formatMilli(product.stockMilli < 0 ? 0 : product.stockMilli)}',
                key: const Key('request-product-chosen'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              key: const Key('request-product-change'),
              onPressed: () {
                setState(() => _product = null);
                WidgetsBinding.instance.addPostFrameCallback((_) => _searchFocus.requestFocus());
              },
              child: const Text('Trocar'),
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SuggestionKeys(
          onMove: (step) {
            if (_results.isEmpty) return;
            setState(() => _highlight = (_highlight + step).clamp(0, _results.length - 1));
          },
          onClose: () => _results.isEmpty ? Navigator.of(context).pop() : setState(() => _results = const []),
          child: TextField(
            key: const Key('request-product'),
            controller: _search,
            focusNode: _searchFocus,
            decoration: InputDecoration(
              labelText: 'Produto: código de barras, código ou nome',
              prefixIcon: ScanIcon(
                icon: Icons.search,
                onCode: (code) {
                  _search.text = code;
                  setState(() {
                    _results = const [];
                    _highlight = -1;
                  });
                  _submitSearch();
                },
              ),
              errorText: _tried ? 'Escolha o produto' : null,
            ),
            onChanged: _onSearch,
            onSubmitted: (_) => _submitSearch(),
          ),
        ),
        for (final (index, product) in _results.indexed)
          ListTile(
            key: Key('request-result-${product.code}'),
            dense: true,
            selected: index == _highlight,
            title: Row(
              spacing: 6,
              children: [
                if (product.controlledClass case final controlledClass?) ControlledMark(controlledClass: controlledClass, size: 18),
                Flexible(child: Text(product.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
              ],
            ),
            subtitle: Text('Código ${product.code} · Estoque ${formatMilli(product.stockMilli < 0 ? 0 : product.stockMilli)}'),
            onTap: () => _pick(product),
          ),
      ],
    );
  }

  Widget _customerRow() {
    final customer = _controller.cart.customer;
    final locked = _controller.cart.locked;
    return InputDecorator(
      decoration: InputDecoration(
        labelText: 'Cliente da encomenda',
        errorText: _tried && customer == null ? 'Identifique o cliente' : null,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              customer == null ? 'Nenhum cliente identificado na venda' : customer.name,
              key: const Key('request-customer'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(
            key: const Key('request-customer-pick'),
            onPressed: locked ? null : _identifyCustomer,
            child: Text(customer == null ? 'Identificar cliente (F4)' : 'Trocar cliente (F4)'),
          ),
        ],
      ),
    );
  }

  Widget _pendingRow(Map<String, dynamic> request) {
    final id = request['id'] as String;
    final note = request['note'] as String?;
    return ListTile(
      key: Key('request-row-$id'),
      contentPadding: EdgeInsets.zero,
      leading: Icon(request['kind'] == 'customer_order' ? Icons.person_pin_outlined : Icons.sticky_note_2_outlined),
      title: Text('${request['code']} · ${request['name']}', maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(note == null ? purchaseRequestSummary(request) : '${purchaseRequestSummary(request)}\nRecado: $note'),
      isThreeLine: note != null,
      trailing: request['canDeliver'] == true
          ? OutlinedButton(
              key: Key('request-deliver-$id'),
              onPressed: _delivering == null ? () => _deliver(request) : null,
              child: const Text('Entregue ao cliente'),
            )
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final unsent = _controller.unsentPurchaseRequests;
    final requests = (_data?['requests'] as List? ?? const []).cast<Map<String, dynamic>>();
    final toDeliver = (_data?['toDeliver'] as num?)?.toInt() ?? 0;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f2): () => _setKind(!_order),
        const SingleActivator(LogicalKeyboardKey.f4): () {
          if (_order) _identifyCustomer();
        },
      },
      child: PdvWindow(
        key: const Key('purchase-request-dialog'),
        title: 'Anotações e encomendas',
        subtitle: 'Anotação: o produto que a loja precisa ter. Encomenda: o produto que um cliente quer. O comprador vê as duas na sugestão de compra.',
        tags: [
          if (_data != null) '${requests.length} ${requests.length == 1 ? 'pendente' : 'pendentes'}',
          if (toDeliver > 0) '$toDeliver para entregar',
          if (unsent.isNotEmpty) '${unsent.length} aguardando envio',
        ],
        closeKey: const Key('purchase-request-close'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Row(
              spacing: 12,
              children: [
                SegmentedButton<bool>(
                  key: const Key('request-kind'),
                  segments: const [
                    ButtonSegment(value: false, icon: Icon(Icons.sticky_note_2_outlined), label: Text('Anotação de compra')),
                    ButtonSegment(value: true, icon: Icon(Icons.person_pin_outlined), label: Text('Encomenda de cliente')),
                  ],
                  selected: {_order},
                  onSelectionChanged: (chosen) => _setKind(chosen.first),
                ),
                const Text('F2 troca', style: TextStyle(fontSize: 12)),
              ],
            ),
            _productField(),
            if (_order) ...[
              _customerRow(),
              NumberField(
                key: const Key('request-quantity'),
                controller: _quantity,
                focusNode: _quantityFocus,
                decimal: true,
                decoration: InputDecoration(
                  labelText: 'Quantidade que o cliente quer',
                  errorText: _tried && _quantityMilli == null ? 'Informe a quantidade' : null,
                ),
              ),
            ],
            TextField(
              key: const Key('request-note'),
              controller: _note,
              focusNode: _noteFocus,
              maxLength: 300,
              decoration: const InputDecoration(labelText: 'Recado para o comprador (opcional)'),
            ),
            if (_error != null) Text(_error!, key: const Key('request-error'), style: TextStyle(color: theme.colorScheme.error)),
            if (_done != null) Text(_done!, key: const Key('request-done')),
            if (unsent.isNotEmpty) ...[
              Text('Aguardando envio à central', style: theme.textTheme.titleMedium),
              for (final item in unsent)
                ListTile(
                  key: Key('request-unsent-${item.id}'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  leading: const Icon(Icons.cloud_upload_outlined),
                  title: Text(item.product, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text([
                    item.customerOrder ? 'Encomenda' : 'Anotação',
                    if (item.quantityMilli != null) 'Quantidade ${formatMilli(item.quantityMilli!)}',
                    if (item.customer != null) 'Cliente ${item.customer}',
                    if (item.note != null) 'Recado: ${item.note}',
                    'Sobe quando a conexão voltar',
                  ].join(' · ')),
                ),
            ],
            Text('Pendentes da loja', style: theme.textTheme.titleMedium),
            if (_loading) const Center(child: Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator())),
            if (!_loading && _listError != null) Text(_listError!, key: const Key('request-list-error')),
            if (!_loading && _data != null && requests.isEmpty) const Text('Nenhuma anotação ou encomenda pendente.', key: Key('request-empty')),
            if (!_loading) for (final request in requests) _pendingRow(request),
          ],
        ),
        actions: [
          const KeysHint(),
          OutlinedButton.icon(
            key: const Key('request-refresh'),
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
            label: const Text('Atualizar'),
          ),
          FilledButton(key: const Key('request-launch'), onPressed: _launch, child: Text(_order ? 'Lançar encomenda' : 'Lançar anotação')),
        ],
      ),
    );
  }
}
