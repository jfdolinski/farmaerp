import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/document.dart';
import '../core/server_clock.dart';
import '../customers/address_editor.dart';
import '../customers/customer_service.dart';
import '../core/error_display.dart';
import '../face/face_widgets.dart';
import '../local/local_database.dart';
import '../terminal/terminal_api.dart';
import '../ui/caps.dart';
import '../ui/pdv_report.dart';
import '../ui/pdv_window.dart';
import '../ui/keys_hint.dart';
import '../ui/date_field.dart';
import 'cart.dart';
import 'customer_statement.dart';
import 'discount.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'reason_field.dart';
import 'remote_release.dart';

/// Desconto no item: percentual, valor ou preço final, ligados (digitar num atualiza os outros). Abre no
/// campo que a pessoa mais usa. Abaixo, as últimas 10 vendas do produto: clicar numa repete o percentual
/// dela. Acima do limite, pede o supervisor na mesma janela.
Future<void> showDiscountDialog(BuildContext context, PosController controller, CartLine line) {
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'desconto'), builder: (_) => _DiscountDialog(controller: controller, line: line));
}

class _DiscountDialog extends StatefulWidget {
  const _DiscountDialog({required this.controller, required this.line});

  final PosController controller;
  final CartLine line;

  @override
  State<_DiscountDialog> createState() => _DiscountDialogState();
}

/// Campos do desconto, na ordem da tela: o código é o que sobe com a venda (forma usada).
const discountModes = ['percent', 'amount', 'final_price'];

class _DiscountDialogState extends State<_DiscountDialog> {
  final _fields = {for (final mode in discountModes) mode: TextEditingController()};
  final _focusOf = {for (final mode in discountModes) mode: FocusNode()};
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _reason = TextEditingController();
  final _codeFocus = FocusNode();
  final _pinFocus = FocusNode();

  /// Campo que vale: o último em que a pessoa digitou (abre no que ela mais usa).
  late String _mode;

  FocusNode get _valueFocus => _focusOf[_mode]!;

  @override
  void initState() {
    super.initState();
    final habit = widget.controller.operator?.discountMode;
    _mode = discountModes.contains(habit) ? habit! : 'percent';
    // Desconto já lançado: os três campos mostram o atual.
    if (widget.line.manualDiscountCents > 0) _fill(widget.line.manualDiscountCents);
    _focus(_valueFocus);
    // As últimas vendas chegam depois, sem travar a digitação.
    widget.controller.loadProductSales(widget.line.product).then((value) {
      if (mounted) setState(() => _history = value);
    });
  }

  ({List<ProductSaleRow> rows, bool local})? _history;

  /// Venda escolhida na lista: o mesmo percentual dela, ajustado ao preço de hoje.
  void _repeat(ProductSaleRow sale) {
    if (_needsRelease) return;
    setState(() {
      _mode = 'percent';
      _error = null;
      _fields['percent']!.text = _plain(sale.discountBp);
      _fill(_cents);
    });
    _focus(_valueFocus);
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
  static String _when(DateTime value) {
    final local = value.toLocal();
    return '${_two(local.day)}/${_two(local.month)}/${local.year} ${_two(local.hour)}:${_two(local.minute)}';
  }

  static String _quantity(int milli) => milli % 1000 == 0 ? '${milli ~/ 1000}' : (milli / 1000).toStringAsFixed(3).replaceAll('.', ',');

  Widget _historyTable() {
    final history = _history;
    if (history == null) return const Text('Buscando as últimas vendas do produto…', key: Key('discount-history-loading'));
    final product = widget.line.product;
    final showCost = widget.controller.canSeeCost;
    final cost = product.costMicros == null ? null : (product.costMicros! / 10000).round();
    final columns = [
      'Venda', 'Data', 'Vendedor', 'Qtde',
      if (showCost) 'Custo médio',
      'Curva', 'Desconto %', 'Desconto R\$', 'Valor vendido',
    ];
    final costColumn = showCost ? 4 : -1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4,
      children: [
        if (history.local) const Text('Sem internet: vendas só deste caixa.', key: Key('discount-history-local')),
        PdvTable(
          key: const Key('discount-history'),
          title: 'Últimas vendas',
          empty: 'Sem vendas deste produto.',
          layoutKey: 'discount.history',
          columns: columns,
          numeric: {3, if (showCost) costColumn, columns.length - 3, columns.length - 2, columns.length - 1},
          rowKeys: [for (var i = 0; i < history.rows.length; i += 1) Key('discount-history-$i')],
          rows: [
            for (final sale in history.rows)
              [
                sale.saleCode,
                _when(sale.soldAt),
                sale.sellerName ?? '',
                _quantity(sale.quantityMilli),
                if (showCost) cost == null ? 'Sem custo' : formatCents(cost),
                product.abcCurve ?? '',
                _plain(sale.discountBp),
                formatCents(sale.discountCents),
                formatCents(sale.totalCents),
              ],
          ],
          onSelect: _needsRelease ? null : (index) => _repeat(history.rows[index]),
        ),
      ],
    );
  }

  static String _plain(int cents) => formatCents(cents).replaceFirst('R\$ ', '');

  /// Mostra o desconto nos campos que não são o que a pessoa está digitando.
  void _fill(int? cents) {
    final gross = widget.line.grossCents;
    for (final mode in discountModes) {
      if (mode == _mode && _fields[mode]!.text.isNotEmpty) continue;
      _fields[mode]!.text = cents == null || gross <= 0
          ? ''
          : switch (mode) {
              'percent' => _plain((cents * 10000 / gross).round()),
              'amount' => _plain(cents),
              _ => _plain(gross - cents),
            };
    }
  }

  void _changed(String mode) {
    setState(() {
      _mode = mode;
      _error = null;
      _fill(_cents);
    });
  }

  void _focus(FocusNode node) => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) node.requestFocus();
  });
  bool _needsRelease = false;
  String? _error;

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    for (final node in _focusOf.values) {
      node.dispose();
    }
    _code.dispose();
    _pin.dispose();
    _reason.dispose();
    _codeFocus.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  /// Desconto em centavos pelo campo que vale. Preço final acima do valor do item: inválido.
  int? get _cents {
    final gross = widget.line.grossCents;
    final typed = parseCents(_fields[_mode]!.text); // no percentual, "8,5" → 850 centésimos de ponto
    if (typed == null) return null;
    return switch (_mode) {
      'percent' => (gross * typed / 10000).round(),
      'amount' => typed,
      _ => typed > gross ? null : gross - typed,
    };
  }

  /// Pedido de liberação à distância do desconto: o percentual vai como valor do limite; acima do
  /// máximo do produto, quem libera precisa da permissão de passar dele. O motivo é digitado antes.
  RemoteReleaseAsk? _remoteAsk() {
    final cents = _cents;
    final line = widget.line;
    if (cents == null || line.grossCents <= 0) return null;
    if (_reason.text.trim().isEmpty) {
      setState(() => _error = 'Digite o motivo antes de pedir a liberação.');
      return null;
    }
    final percentBp = (cents * 10000 / line.grossCents).ceil();
    final ruleMax = line.product.maxDiscountAt(pdvNow());
    final aboveRule = ruleMax != null && percentBp > ruleMax && !widget.controller.can('sales.discount_override');
    final percent = formatCents(percentBp).replaceFirst('R\$ ', '');
    return (
      permission: aboveRule ? 'sales.discount_override' : 'sales.sell',
      description: releaseSummary('Desconto de $percent% em ${line.product.name}'),
      limitType: 'sale_discount',
      value: percentBp / 100,
    );
  }

  Future<void> _apply() async {
    final cents = _cents;
    if (cents == null) {
      setState(() => _error = switch (_mode) {
            'percent' => 'Digite o percentual, por exemplo 5 ou 7,5.',
            'amount' => 'Digite o valor do desconto, por exemplo 1,50.',
            _ => 'Digite o preço final, até ${formatCents(widget.line.grossCents)}.',
          });
      _focus(_valueFocus);
      return;
    }
    if (!_needsRelease) {
      final need = widget.controller.applyDiscount(widget.line, cents, mode: _mode);
      if (widget.controller.notice != null) {
        setState(() => _error = widget.controller.notice!.message);
        _focus(_valueFocus);
        return;
      }
      if (need == DiscountNeed.release) {
        setState(() {
          _needsRelease = true;
          _error = null;
        });
        _focus(_codeFocus);
        return;
      }
      if (mounted) Navigator.pop(context);
      return;
    }
    final ok = await widget.controller.releaseDiscount(widget.line, cents, _code.text, _pin.text, _reason.text, mode: _mode);
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {
        _error = widget.controller.notice?.message;
        _pin.clear();
      });
      _focus(_code.text.trim().isEmpty ? _codeFocus : _pinFocus);
    }
  }

  @override
  Widget build(BuildContext context) {
    final line = widget.line;
    final notice = _needsRelease ? ErrorDisplay.fromCode('FA978') : null;
    return PdvWindow(
      title: 'Desconto no item',
      subtitle: line.product.name,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        // Folga entre os campos: o rótulo de cima não encosta no texto.
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Valor do item: ${formatCents(line.grossCents)}'),
          if (line.product.maxDiscountBp != null)
            Text('Máximo do produto: ${formatCents(line.product.maxDiscountBp!).replaceFirst('R\$ ', '')}%'),
          const SizedBox(height: 8),
          Row(
            spacing: 8,
            children: [
              for (final (mode, key, label) in const [
                ('percent', 'discount-percent', 'Desconto (%)'),
                ('amount', 'discount-amount', 'Desconto (R\$)'),
                ('final_price', 'discount-final', 'Preço final (R\$)'),
              ])
                Expanded(
                  child: NumberField(
                    key: Key(key),
                    controller: _fields[mode]!,
                    focusNode: _focusOf[mode],
                    decimal: true,
                    enabled: !_needsRelease,
                    decoration: InputDecoration(labelText: label),
                    onChanged: (_) => _changed(mode),
                    onSubmitted: (_) => _apply(),
                  ),
                ),
            ],
          ),
          if (notice != null) ...[
            const SizedBox(height: 12),
            Text(notice.message, style: const TextStyle(fontWeight: FontWeight.bold)),
            Text(notice.action),
            TextField(
              key: const Key('supervisor-code'),
              controller: _code,
              focusNode: _codeFocus,
              onSubmitted: (_) => _pinFocus.requestFocus(),
              decoration: const InputDecoration(labelText: 'Código do supervisor'),
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            ),
            TextField(
              key: const Key('supervisor-pin'),
              controller: _pin,
              focusNode: _pinFocus,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'PIN do supervisor'),
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
            ),
            FaceApproveButton(
              controller: widget.controller,
              onApproved: (code) {
                _code.text = code;
                _pin.clear();
                _apply();
              },
            ),
            ReasonField(
              pos: widget.controller,
              place: 'discount.release',
              fieldKey: const Key('release-reason'),
              controller: _reason,
            ),
            RemoteReleaseButton(controller: widget.controller, ask: _remoteAsk, onApproved: _apply),
          ],
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, key: const Key('discount-error'))),
          if (!_needsRelease) _historyTable(),
        ],
      ),
      actions: [
        const KeysHint(),
        if (line.manualDiscountCents > 0)
          TextButton(
            onPressed: () {
              widget.controller.applyDiscount(line, 0);
              Navigator.pop(context);
            },
            child: const Text('Tirar o desconto'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(
          key: const Key('discount-apply'),
          onPressed: widget.controller.busy ? null : _apply,
          child: Text(_needsRelease ? 'Liberar' : 'Aplicar'),
        ),
      ],
    );
  }
}

/// Venda abaixo da margem mínima da loja: outra pessoa com a permissão libera aqui (código e PIN,
/// câmera ou à distância). O operador não vê custo nem margem.
class MarginPanel extends StatefulWidget {
  const MarginPanel({super.key, required this.controller});

  final PosController controller;

  @override
  State<MarginPanel> createState() => _MarginPanelState();
}

class _MarginPanelState extends State<MarginPanel> {
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _codeFocus = FocusNode();
  final _pinFocus = FocusNode();
  final _approveFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _codeFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _code.dispose();
    _pin.dispose();
    _codeFocus.dispose();
    _pinFocus.dispose();
    _approveFocus.dispose();
    super.dispose();
  }

  Future<void> _approve() async {
    await widget.controller.releaseMargin(_code.text, _pin.text);
    _pin.clear();
    if (mounted && widget.controller.marginBlocked) {
      (_code.text.trim().isEmpty ? _codeFocus : _pinFocus).requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      key: const Key('margin-panel'),
      color: colors.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // O aviso da margem fica só em cima, acima dos itens: aqui, só quem libera.
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('margin-code'),
                    controller: _code,
                    focusNode: _codeFocus,
                    onSubmitted: (_) => _pinFocus.requestFocus(),
                    decoration: const InputDecoration(labelText: 'Código de quem libera'),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const Key('margin-pin'),
                    controller: _pin,
                    focusNode: _pinFocus,
                    // Enter no PIN leva ao Liberar; outro Enter libera.
                    onSubmitted: (_) => _approveFocus.requestFocus(),
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'PIN'),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                  ),
                ),
              ],
            ),
            FaceApproveButton(
              controller: widget.controller,
              onApproved: (code) {
                _code.text = code;
                _pin.clear();
                _approve();
              },
            ),
            RemoteReleaseButton(
              controller: widget.controller,
              ask: () => widget.controller.marginBlocked
                  ? (
                      permission: 'sales.margin_release',
                      description: releaseSummary(
                        'Venda abaixo da margem mínima: ${formatCents(widget.controller.cart.totalCents)}',
                      ),
                      limitType: null,
                      value: null,
                    )
                  : null,
              onApproved: _approve,
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  key: const Key('margin-cancel'),
                  onPressed: widget.controller.cancelMarginRelease,
                  child: const Text('Rever a venda'),
                ),
                FilledButton(
                  key: const Key('margin-approve'),
                  focusNode: _approveFocus,
                  onPressed: widget.controller.busy ? null : _approve,
                  child: const Text('Liberar'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Venda sem estoque com o PDV sem internet há bastante tempo: o gerente autoriza aqui.
class ZeroStockPanel extends StatefulWidget {
  const ZeroStockPanel({super.key, required this.controller, required this.pending, this.focusNode});

  final PosController controller;
  final PendingZeroStock pending;
  final FocusNode? focusNode;

  @override
  State<ZeroStockPanel> createState() => _ZeroStockPanelState();
}

class _ZeroStockPanelState extends State<ZeroStockPanel> {
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _pinFocus = FocusNode();

  @override
  void dispose() {
    _code.dispose();
    _pin.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  Future<void> _approve() async {
    await widget.controller.approveZeroStock(_code.text, _pin.text);
    _pin.clear();
    if (mounted && widget.controller.pendingZeroStock != null) {
      (_code.text.trim().isEmpty ? widget.focusNode : _pinFocus)?.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = widget.pending;
    final offline = pending.minutesOffline;
    final stock = pending.product.stockMilli;
    final colors = Theme.of(context).colorScheme;
    return Card(
      key: const Key('zero-stock-panel'),
      color: colors.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${pending.product.name}: o estoque fica negativo (saldo ${stock < 0 ? '-' : ''}${formatMilli(stock.abs())}).',
              key: const Key('zero-stock-title'),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            Text(
              '${offline == null ? '' : 'O PDV está sem sincronizar há ${offline ~/ 60 > 0 ? '${offline ~/ 60} h ' : ''}${offline % 60} min. '}'
              'Para vender assim, quem tem "Vender com estoque negativo" digita o código e o PIN. Fica registrado para conferência.',
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('zero-stock-code'),
                    controller: _code,
                    focusNode: widget.focusNode,
                    onSubmitted: (_) => _pinFocus.requestFocus(),
                    decoration: const InputDecoration(labelText: 'Código de quem libera'),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const Key('zero-stock-pin'),
                    controller: _pin,
                    focusNode: _pinFocus,
                    onSubmitted: (_) => _approve(),
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'PIN'),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                  ),
                ),
              ],
            ),
            FaceApproveButton(
              controller: widget.controller,
              onApproved: (code) {
                _code.text = code;
                _pin.clear();
                _approve();
              },
            ),
            RemoteReleaseButton(
              controller: widget.controller,
              ask: () {
                final pending = widget.controller.pendingZeroStock;
                if (pending == null) return null;
                return (
                  permission: 'sales.zero_stock_release',
                  description: releaseSummary('Venda sem estoque: ${pending.product.name}'),
                  limitType: null,
                  value: null,
                );
              },
              onApproved: _approve,
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: widget.controller.cancelZeroStock, child: const Text('Não vender')),
                FilledButton(
                  key: const Key('zero-stock-approve'),
                  onPressed: widget.controller.busy ? null : _approve,
                  child: const Text('Liberar'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Estoque do produto nas filiais (com internet), em tabela, com a curva ABC de cada filial.
Future<void> showNetworkStock(BuildContext context, PosController controller, SaleProduct product) async {
  final rows = await controller.stockElsewhere(product);
  if (rows == null || !context.mounted) return;
  await showDialog<void>(
    context: context,
    routeSettings: const RouteSettings(name: 'estoque-filiais'),
    builder: (context) => PdvWindow(
      key: const Key('network-stock'),
      title: 'Estoque nas filiais',
      subtitle: product.name,
      content: PdvTable(
        title: 'Filiais',
        empty: 'Nenhuma filial encontrada.',
        layoutKey: 'product.network_stock',
        columns: const ['Filial', 'Cidade', 'Telefone', 'Estoque', 'Curva ABC'],
        numeric: const {3},
        rowKeys: [for (final row in rows) Key('network-${row['branch_id']}')],
        rows: [
          for (final row in rows)
            [
              '${row['branch_name']}${row['own'] == true ? ' (esta filial)' : ''}',
              row['city'] as String? ?? '',
              row['phone'] as String? ?? '',
              formatMilli(((row['quantity'] as num) * 1000).round().clamp(0, 1 << 40)),
              row['abc_curve'] as String? ?? 'Sem curva',
            ],
        ],
      ),
      actions: [TextButton(autofocus: true, onPressed: () => Navigator.pop(context), child: const Text('Fechar'))],
    ),
  );
}

/// Identificação do cliente: busca com internet (ou entre os guardados) e escolha.
/// Histórico do cliente da venda: ticket médio, compras dos últimos 30 dias e recorrentes.
/// Extrato do cliente da venda, na tela toda.
Future<void> showCustomerHistoryDialog(BuildContext context, PosController controller) {
  final customer = controller.cart.customer;
  final service = controller.customers;
  if (customer == null || service == null) return Future.value();
  return showDialog<void>(
    context: context,
    routeSettings: const RouteSettings(name: 'extrato-cliente'),
    builder: (_) => CustomerStatement(customer: customer, history: service.history(customer.id)),
  );
}

Future<void> showCustomerDialog(BuildContext context, PosController controller) {
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'clientes'), builder: (_) => _CustomerDialog(controller: controller));
}

class _CustomerDialog extends StatefulWidget {
  const _CustomerDialog({required this.controller});

  final PosController controller;

  @override
  State<_CustomerDialog> createState() => _CustomerDialogState();
}

class _CustomerDialogState extends State<_CustomerDialog> {
  final _query = TextEditingController();
  List<CustomerSummary> _results = const [];
  bool? _online;
  String? _error;
  bool _searching = false;
  int _highlight = -1;
  int _sequence = 0;
  Timer? _typing;

  // Cadastro na tela de vendas (com internet).
  bool _creating = false;
  final _newName = TextEditingController();
  final _newDocument = TextEditingController();
  final _newPhone = TextEditingController();
  final _newBirth = TextEditingController();
  bool _cashbackConsent = false;
  bool _marketingConsent = false;
  bool _purchaseEmailConsent = false;
  bool _whatsappConsent = false;
  final _newEmail = TextEditingController();
  bool _tried = false;
  String? _createError;
  bool _duplicate = false;

  // Pessoa jurídica: o que a NF-e exige do destinatário. A consulta do CNPJ preenche o que achar.
  bool _company = false;
  final _cnpj = TextEditingController();
  final _legalName = TextEditingController();
  final _tradeName = TextEditingController();
  final _stateRegistration = TextEditingController();
  final _email = TextEditingController();

  /// Endereço: obrigatório e completo na pessoa jurídica (NF-e); opcional na física (entrega).
  final _address = AddressFields();

  /// Pessoa física: o operador abriu o endereço.
  bool _withAddress = false;

  /// 1 contribuinte, 2 isento, 9 não contribuinte; null segue a inscrição.
  int? _ieIndicator;
  bool _lookingUp = false;
  String? _lookupMessage;

  List<TextEditingController> get _companyFields => [_cnpj, _legalName, _tradeName, _stateRegistration, _email];

  @override
  void dispose() {
    _typing?.cancel();
    for (final field in [_query, _newName, _newDocument, _newPhone, _newBirth, _newEmail, ..._companyFields]) {
      field.dispose();
    }
    _address.dispose();
    super.dispose();
  }

  /// Supervisor que liberou o cadastro (quem está no terminal não tem "Cadastrar cliente no PDV").
  String? _authorizedBy;

  /// Abre o cadastro aproveitando o que foi digitado na busca (CPF ou nome). Sem a permissão,
  /// pede antes a liberação de um supervisor.
  Future<void> _startCreating() async {
    if (!widget.controller.can('pdv.customer_create') && _authorizedBy == null) {
      final released = await showRegistrationRelease(context, widget.controller, permission: 'pdv.customer_create', what: 'cliente');
      if (!mounted || released == null) return;
      _authorizedBy = released;
    }
    final typed = _query.text.trim();
    final digits = typed.replaceAll(RegExp(r'[^0-9]'), '');
    setState(() {
      _creating = true;
      _createError = null;
      _duplicate = false;
      final onlyDocument = digits.length >= typed.replaceAll(RegExp(r'[\s.\-/]'), '').length;
      if (digits.length == 11 && onlyDocument) {
        _newDocument.text = digits;
      } else if (digits.length == 14 && onlyDocument) {
        // CNPJ digitado na busca: o cadastro já abre como pessoa jurídica.
        _company = true;
        _cnpj.text = digits;
      } else if (isValidCnpj(typed) && RegExp(r'^[0-9A-Za-z.\-/\s]+$').hasMatch(typed)) {
        // CNPJ alfanumérico digitado na busca: também abre como pessoa jurídica.
        _company = true;
        _cnpj.text = typed.replaceAll(RegExp(r'[^0-9A-Za-z]'), '').toUpperCase();
      } else if (typed.isNotEmpty && digits.isEmpty) {
        _newName.text = typed;
      }
    });
  }

  DateTime? get _birth {
    final match = RegExp(r'^(\d{2})/(\d{2})/(\d{4})$').firstMatch(_newBirth.text.trim());
    if (match == null) return null;
    final day = int.parse(match[1]!), month = int.parse(match[2]!), year = int.parse(match[3]!);
    final value = DateTime(year, month, day);
    return value.day == day && value.month == month && year >= 1900 && !value.isAfter(pdvNow()) ? value : null;
  }

  /// Campos com problema, conferidos aqui antes de ir à central.
  Map<String, String> get _newErrors => {
    if (_newName.text.trim().length < 3) 'name': 'Informe o nome completo',
    if (!isValidCpf(_newDocument.text)) 'document': 'CPF inválido',
    if (_newPhone.text.trim().isNotEmpty && !RegExp(r'^\d{10,11}$').hasMatch(_newPhone.text.replaceAll(RegExp(r'[^0-9]'), '')))
      'phone': 'Telefone com DDD (10 ou 11 dígitos)',
    if (_newBirth.text.trim().isNotEmpty && _birth == null) 'birth': 'Data inválida (dd/mm/aaaa)',
    if (_newEmail.text.trim().isNotEmpty && !_validEmail(_newEmail.text)) 'email': 'E-mail inválido',
    if (_purchaseEmailConsent && _newEmail.text.trim().isEmpty) 'email': 'Informe o e-mail para receber as compras',
    // Endereço da pessoa física é opcional; começado, precisa fechar (rua, cidade e UF).
    if (_withAddress && !_address.isEmpty) ..._address.errors(),
  };

  static bool _validEmail(String value) => RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(value.trim());

  String _digits(TextEditingController field) => field.text.replaceAll(RegExp(r'[^0-9]'), '');

  /// Campos da pessoa jurídica com problema. O endereço é todo obrigatório (vai na NF-e).
  Map<String, String> get _companyErrors {
    final registration = _stateRegistration.text.trim().toUpperCase();
    final numbered = RegExp(r'^\d+$').hasMatch(_digits(_stateRegistration)) && registration != 'ISENTO';
    return {
      if (!isValidCnpj(_cnpj.text)) 'cnpj': 'CNPJ inválido',
      if (_legalName.text.trim().length < 3) 'legalName': 'Informe a razão social',
      if (registration.isNotEmpty && registration != 'ISENTO' && _digits(_stateRegistration).isEmpty) 'ie': 'Números ou ISENTO',
      if (_ieIndicator == 1 && !numbered) 'ie': 'Contribuinte precisa da inscrição com número',
      if (_ieIndicator == 2 && numbered) 'ie': 'Isento não tem inscrição com número',
      if (_email.text.trim().isNotEmpty && !RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(_email.text.trim())) 'email': 'E-mail inválido',
      if (_purchaseEmailConsent && _email.text.trim().isEmpty) 'email': 'Informe o e-mail para receber as compras',
      if (_newPhone.text.trim().isNotEmpty && !RegExp(r'^\d{10,11}$').hasMatch(_digits(_newPhone))) 'phone': 'Telefone com DDD (10 ou 11 dígitos)',
      ..._address.errors(complete: true),
    };
  }

  CompanyCustomer get _companyData => CompanyCustomer(
    cnpj: _cnpj.text,
    legalName: _legalName.text,
    tradeName: _tradeName.text,
    stateRegistration: _stateRegistration.text.trim().toUpperCase() == 'ISENTO' ? 'ISENTO' : _digits(_stateRegistration),
    ieIndicator: _ieIndicator,
    email: _email.text,
    phone: _newPhone.text,
    postalCode: _address.postalCode.text,
    street: _address.street.text,
    streetNumber: _address.number.text,
    complement: _address.complement.text,
    district: _address.district.text,
    city: _address.city.text,
    cityCode: _address.cityCode.text,
    state: _address.state.text,
  );

  /// Preenche o cadastro pelo CNPJ (com internet). O que vier substitui o que está nos campos.
  Future<void> _lookup() async {
    if (!isValidCnpj(_cnpj.text)) {
      setState(() {
        _tried = true;
        _lookupMessage = null;
      });
      return;
    }
    setState(() {
      _lookingUp = true;
      _lookupMessage = null;
    });
    final result = await widget.controller.lookupCnpj(_cnpj.text, authorizedBy: _authorizedBy);
    if (!mounted) return;
    final data = result.data;
    setState(() {
      _lookingUp = false;
      if (data == null) {
        final display = ErrorDisplay.fromCode(result.code ?? 'FA000');
        _lookupMessage = '${display.message} ${display.action} Preencha os campos à mão.';
        return;
      }
      void put(TextEditingController field, String? value) => field.text = value ?? '';
      put(_legalName, data.legalName);
      put(_tradeName, data.tradeName);
      put(_email, data.email);
      put(_newPhone, data.phone);
      put(_address.postalCode, data.postalCode);
      put(_address.street, data.street);
      put(_address.number, data.streetNumber);
      put(_address.complement, data.complement);
      put(_address.district, data.district);
      put(_address.city, data.city);
      put(_address.cityCode, data.cityCode);
      put(_address.state, data.state);
      _addressVersion++;
      _lookupMessage = 'Dados da Receita preenchidos. Confira e informe a inscrição estadual.';
    });
  }

  Future<void> _create() async {
    setState(() {
      _tried = true;
      _createError = null;
      _duplicate = false;
    });
    if (_company ? _companyErrors.isNotEmpty : _newErrors.isNotEmpty) return;
    final code = await widget.controller.createCustomer(
      name: _newName.text,
      document: _newDocument.text.replaceAll(RegExp(r'[^0-9]'), ''),
      phone: _newPhone.text.replaceAll(RegExp(r'[^0-9]'), ''),
      birthDate: _company ? null : _birth,
      company: _company ? _companyData : null,
      email: _company ? null : _newEmail.text,
      address: _company || !_withAddress || _address.isEmpty ? null : _address.toJson(),
      cashbackConsent: _cashbackConsent,
      marketingConsent: _marketingConsent,
      purchaseEmailConsent: _purchaseEmailConsent,
      whatsappConsent: _whatsappConsent,
      authorizedBy: _authorizedBy,
    );
    if (!mounted) return;
    if (code == null) {
      Navigator.pop(context);
      return;
    }
    final display = ErrorDisplay.fromCode(code);
    setState(() {
      _createError = '${display.message} ${display.action}';
      _duplicate = code == 'FA901';
    });
  }

  /// CPF ou CNPJ já cadastrado: volta para a busca pelo documento.
  void _searchDuplicate() {
    setState(() {
      _creating = false;
      _query.text = (_company ? _cnpj : _newDocument).text.replaceAll(RegExp(r'[^0-9A-Za-z]'), '');
    });
    _search();
  }

  /// Campos da pessoa jurídica: CNPJ com a busca dos dados, inscrição e indicador, contato e endereço.
  List<Widget> _companyForm(
    Map<String, String> errors,
    Widget Function(String key, String label, TextEditingController controller, {TextInputType? keyboard, String? hint}) field,
  ) {
    Widget pair(Widget first, Widget second, {int flex = 2}) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [Expanded(flex: flex, child: first), Expanded(child: second)],
    );
    return [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Expanded(child: field('cnpj', 'CNPJ', _cnpj, keyboard: TextInputType.number)),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: OutlinedButton(
              key: const Key('customer-new-lookup'),
              onPressed: _lookingUp ? null : _lookup,
              child: Text(_lookingUp ? 'Buscando...' : 'Buscar dados do CNPJ'),
            ),
          ),
        ],
      ),
      if (_lookupMessage != null) Text(_lookupMessage!, key: const Key('customer-new-lookup-message')),
      field('legalName', 'Razão social', _legalName),
      field('tradeName', 'Nome fantasia (opcional)', _tradeName),
      pair(
        field('ie', 'Inscrição estadual', _stateRegistration, hint: 'Números ou ISENTO'),
        DropdownButtonFormField<int?>(
          key: const Key('customer-new-ie-indicator'),
          initialValue: _ieIndicator,
          decoration: const InputDecoration(labelText: 'Contribuinte do ICMS'),
          items: const [
            DropdownMenuItem(value: null, child: Text('Pela inscrição')),
            DropdownMenuItem(value: 1, child: Text('Contribuinte')),
            DropdownMenuItem(value: 2, child: Text('Isento')),
            DropdownMenuItem(value: 9, child: Text('Não contribuinte')),
          ],
          onChanged: (value) => setState(() => _ieIndicator = value),
        ),
        flex: 1,
      ),
      pair(
        field('email', 'E-mail para a NF-e (opcional)', _email, keyboard: TextInputType.emailAddress),
        field('phone', 'Telefone com DDD (opcional)', _newPhone, keyboard: TextInputType.phone),
      ),
      Text('Endereço (vai na NF-e)', style: Theme.of(context).textTheme.titleSmall),
      _addressEditor(errors, withLabel: false),
    ];
  }

  /// Muda quando a consulta do CNPJ preenche o endereço: o editor recomeça com o que veio.
  int _addressVersion = 0;

  Widget _addressEditor(Map<String, String> errors, {bool withLabel = true}) => AddressEditor(
    key: ValueKey('customer-address-$_addressVersion'),
    fields: _address,
    postal: widget.controller.postal,
    errors: errors,
    withLabel: withLabel,
    keyPrefix: 'customer-new',
    onChanged: () => _tried ? setState(() {}) : null,
  );

  Widget _createForm() {
    final errors = !_tried ? const <String, String>{} : _company ? _companyErrors : _newErrors;
    Widget field(String key, String label, TextEditingController controller, {TextInputType? keyboard, String? hint}) => TextField(
      key: Key('customer-new-$key'),
      controller: controller,
      keyboardType: keyboard,
      decoration: InputDecoration(labelText: label, hintText: hint, errorText: errors[key]),
      onChanged: (_) => _tried ? setState(() {}) : null,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      // Folga entre os campos: o rótulo de cima não encosta no texto.
      spacing: 10,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<bool>(
          key: const Key('customer-new-kind'),
          segments: const [
            ButtonSegment(value: false, label: Text('Pessoa física')),
            ButtonSegment(value: true, label: Text('Pessoa jurídica')),
          ],
          selected: {_company},
          onSelectionChanged: (value) => setState(() {
            _company = value.first;
            _createError = null;
            _duplicate = false;
          }),
        ),
        if (_company) ..._companyForm(errors, field) else ...[
        field('name', 'Nome completo', _newName),
        field('document', 'CPF', _newDocument, keyboard: TextInputType.number),
        field('phone', 'Telefone com DDD (opcional)', _newPhone, keyboard: TextInputType.phone),
        field('email', 'E-mail (opcional)', _newEmail, keyboard: TextInputType.emailAddress),
        DateField(
          key: const Key('customer-new-birth'),
          controller: _newBirth,
          label: 'Nascimento (opcional)',
          errorText: errors['birth'],
          lastDate: pdvNow(),
          onChanged: (_) => _tried ? setState(() {}) : null,
        ),
        // Endereço da pessoa física é opcional: fica recolhido (o Enter na data continua cadastrando).
        if (_withAddress) ...[
          Text('Endereço (para entrega)', style: Theme.of(context).textTheme.titleSmall),
          _addressEditor(errors),
        ] else
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('customer-new-add-address'),
              onPressed: () => setState(() => _withAddress = true),
              icon: const Icon(Icons.add_home_outlined),
              label: const Text('Incluir endereço (para entrega)'),
            ),
          ),
        ],
        CheckboxListTile(
          key: const Key('customer-new-cashback'),
          contentPadding: EdgeInsets.zero,
          value: _cashbackConsent,
          onChanged: (value) => setState(() => _cashbackConsent = value ?? false),
          title: const Text('Aceita participar do cashback'),
        ),
        CheckboxListTile(
          key: const Key('customer-new-marketing'),
          contentPadding: EdgeInsets.zero,
          value: _marketingConsent,
          onChanged: (value) => setState(() => _marketingConsent = value ?? false),
          title: const Text('Aceita receber ofertas'),
        ),
        CheckboxListTile(
          key: const Key('customer-new-purchase-email'),
          contentPadding: EdgeInsets.zero,
          value: _purchaseEmailConsent,
          onChanged: (value) => setState(() => _purchaseEmailConsent = value ?? false),
          title: const Text('Aceita receber as compras por e-mail'),
        ),
        CheckboxListTile(
          key: const Key('customer-new-whatsapp'),
          contentPadding: EdgeInsets.zero,
          value: _whatsappConsent,
          onChanged: (value) => setState(() => _whatsappConsent = value ?? false),
          title: const Text('Aceita receber mensagens pelo WhatsApp (nota da compra e avisos do crediário)'),
        ),
        const Text('Os dados ficam protegidos (LGPD) e só são usados para as compras e o que o cliente aceitou acima.'),
        if (_createError != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_createError!, key: const Key('customer-new-error')),
          ),
        if (_duplicate)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('customer-new-find'),
              onPressed: _searchDuplicate,
              child: const Text('Buscar o cliente por este CPF'),
            ),
          ),
      ],
    );
  }

  /// Sugestões enquanto digita: a partir de 3 letras, com uma pausa curta entre as teclas.
  void _onTyping(String text) {
    _typing?.cancel();
    if (text.trim().length < 3) return;
    _typing = Timer(const Duration(milliseconds: 350), () {
      if (mounted && _query.text == text) _search();
    });
  }

  Future<void> _search() async {
    final service = widget.controller.customers;
    if (service == null) return;
    final sequence = ++_sequence;
    final text = _query.text;
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final result = await service.search(text);
      // Resposta velha (o operador continuou digitando): ignora.
      if (!mounted || sequence != _sequence) return;
      setState(() {
        _results = result.customers;
        _online = result.online;
        _highlight = result.customers.isEmpty ? -1 : 0;
        if (result.customers.isEmpty) _error = 'Nenhum cliente encontrado.';
      });
    } on ApiException catch (error) {
      if (mounted && sequence == _sequence) setState(() => _error = ErrorDisplay.fromCode(error.code).message);
    } finally {
      if (mounted && sequence == _sequence) setState(() => _searching = false);
    }
  }

  Future<void> _choose(CustomerSummary customer) async {
    await widget.controller.selectCustomer(customer.id);
    if (mounted) Navigator.pop(context);
  }

  /// Enter: escolhe a sugestão marcada; sem sugestão, busca.
  void _submit() {
    _typing?.cancel();
    if (_highlight >= 0 && _highlight < _results.length) {
      _choose(_results[_highlight]);
    } else {
      _search();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PdvWindow(
      title: _creating ? 'Cadastrar cliente' : 'Identificar o cliente',
      content: _creating ? SingleChildScrollView(child: _createForm()) : Column(
        mainAxisSize: MainAxisSize.min,
        // Folga entre os campos: o rótulo de cima não encosta no texto.
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SuggestionKeys(
            onMove: (step) {
              if (_results.isEmpty) return;
              setState(() => _highlight = (_highlight + step).clamp(0, _results.length - 1));
            },
            onClose: () => Navigator.pop(context),
            child: TextField(
              key: const Key('customer-query'),
              controller: _query,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'Nome, código ou CPF/CNPJ', helperText: 'As sugestões aparecem a partir de 3 letras.'),
              onChanged: (text) {
                _onTyping(text);
                setState(() {});
              },
              onSubmitted: (_) => _submit(),
            ),
          ),
          if (_online == false)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Sem internet: a lista mostra só os clientes já usados neste terminal.', key: Key('customer-offline')),
            ),
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!)),
          if (_searching) const LinearProgressIndicator(),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final (index, customer) in _results.indexed)
                  ListTile(
                    key: Key('customer-${customer.code}'),
                    selected: index == _highlight,
                    selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
                    title: Text(customer.name),
                    subtitle: Text([
                      'Código ${customer.code}',
                      ?customer.documentMasked,
                      if (customer.city != null) '${customer.city}/${customer.state ?? ''}',
                    ].join(' · ')),
                    onTap: () => _choose(customer),
                  ),
              ],
            ),
          ),
        ],
      ),
      actions: [
        const KeysHint(),
        if (_creating) ...[
          TextButton(key: const Key('customer-new-back'), onPressed: () => setState(() => _creating = false), child: const Text('Voltar à busca')),
          FilledButton(
            key: const Key('customer-new-save'),
            onPressed: widget.controller.busy ? null : _create,
            child: const Text('Cadastrar e usar na venda'),
          ),
        ] else ...[
          TextButton(key: const Key('customer-new'), onPressed: _startCreating, child: const Text('Cadastrar cliente')),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Fechar')),
          FilledButton(key: const Key('customer-search'), onPressed: _searching ? null : _search, child: const Text('Buscar')),
        ],
      ],
    );
  }
}

/// Cancelar uma venda deste caixa (a última, ou a escolhida na consulta de vendas: [saleId] e
/// [saleCode]): motivo (vai para a Sefaz) e a liberação do supervisor. A central cancela a nota e
/// desfaz a venda. Devolve true quando cancelou.
Future<bool> showCancelSaleDialog(BuildContext context, PosController controller, {String? saleId, String? saleCode}) async {
  final done = await showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'cancelar-venda'),
    builder: (_) => _CancelSaleDialog(controller: controller, saleId: saleId, saleCode: saleCode),
  );
  return done ?? false;
}

class _CancelSaleDialog extends StatefulWidget {
  const _CancelSaleDialog({required this.controller, this.saleId, this.saleCode});

  final PosController controller;
  final String? saleId;
  final String? saleCode;

  @override
  State<_CancelSaleDialog> createState() => _CancelSaleDialogState();
}

class _CancelSaleDialogState extends State<_CancelSaleDialog> {
  final _reason = TextEditingController();
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _codeFocus = FocusNode();
  final _pinFocus = FocusNode();
  String? _error;

  @override
  void dispose() {
    _reason.dispose();
    _code.dispose();
    _pin.dispose();
    _codeFocus.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_reason.text.trim().length < 15) {
      setState(() => _error = 'Escreva o motivo com pelo menos 15 letras.');
      return;
    }
    final saleId = widget.saleId;
    final ok = saleId == null
        ? await widget.controller.cancelLastSale(reason: _reason.text, supervisorCode: _code.text, supervisorPin: _pin.text)
        : await widget.controller.cancelSale(
            saleId: saleId,
            saleCode: widget.saleCode ?? '',
            reason: _reason.text,
            supervisorCode: _code.text,
            supervisorPin: _pin.text,
          );
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      final notice = widget.controller.notice;
      _error = widget.controller.info?.startsWith('Sem resposta') ?? false
          ? widget.controller.info
          : (notice == null ? null : '${notice.message} ${notice.action}');
      _pin.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final code = widget.saleId == null ? widget.controller.lastSale?.code : widget.saleCode;
    final document = widget.saleId == null ? widget.controller.cancelableNfce : widget.controller.cancelableDocument(widget.saleId!);
    return PdvWindow(
      size: PdvWindowSize.compact,
      title: 'Cancelar a venda ${code ?? ''}',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        // Folga entre os campos: o rótulo de cima não encosta no texto.
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('A ${(document?.isNfe ?? false) ? 'NF-e' : 'NFC-e'} é cancelada na Sefaz e a venda é desfeita '
              '(estoque, pagamentos, cashback e crediário). Precisa de internet e da liberação de um supervisor.'),
          ReasonField(
            pos: widget.controller,
            place: 'nfce.cancel',
            fieldKey: const Key('cancel-reason'),
            controller: _reason,
            autofocus: true,
            minLength: 15,
            maxLength: 255,
            label: 'Motivo (mínimo 15 letras)',
            onSubmitted: (_) => _codeFocus.requestFocus(),
          ),
          TextField(
            key: const Key('cancel-supervisor-code'),
            controller: _code,
            focusNode: _codeFocus,
            onSubmitted: (_) => _pinFocus.requestFocus(),
            decoration: const InputDecoration(labelText: 'Código do supervisor'),
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          ),
          TextField(
            key: const Key('cancel-supervisor-pin'),
            controller: _pin,
            focusNode: _pinFocus,
            obscureText: true,
            onSubmitted: (_) => _confirm(),
            decoration: const InputDecoration(labelText: 'PIN do supervisor'),
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
          ),
          RemoteReleaseButton(
            controller: widget.controller,
            // O motivo vai para a Sefaz: é conferido antes de pedir.
            ask: () {
              if (_reason.text.trim().length < 15) {
                setState(() => _error = 'Escreva o motivo com pelo menos 15 letras.');
                return null;
              }
              final code = widget.saleCode ?? widget.controller.lastSale?.code ?? '';
              return (
                permission: 'fiscal.cancel',
                description: releaseSummary('Cancelar a venda $code e a nota fiscal dela'),
                limitType: null,
                value: null,
              );
            },
            onApproved: _confirm,
          ),
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, key: const Key('cancel-error'))),
        ],
      ),
      actions: [
        const KeysHint(),
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Voltar')),
        FilledButton(
          key: const Key('cancel-confirm'),
          onPressed: widget.controller.busy ? null : _confirm,
          child: Text(widget.controller.busy ? 'Cancelando...' : 'Cancelar a venda'),
        ),
      ],
    );
  }
}

/// Pede o que falta para uma operação com permissão: quem está no terminal e tem a permissão só
/// confirma; quem não tem chama um supervisor (código e PIN). [onConfirm] recebe o código e o PIN
/// (vazios quando não precisa) e devolve true quando deu certo; o erro vem do aviso do controller.
class ReleaseDialog extends StatefulWidget {
  const ReleaseDialog({
    super.key,
    required this.controller,
    required this.title,
    required this.message,
    required this.needsSupervisor,
    required this.confirmLabel,
    required this.onConfirm,
    this.supervisorHint = 'Você não tem esta permissão: chame um supervisor para liberar.',
    this.remote,
    this.extra,
  });

  final PosController controller;
  final String title;
  final String message;
  final bool needsSupervisor;
  final String supervisorHint;
  final String confirmLabel;
  final Future<bool> Function(String code, String pin) onConfirm;

  /// Pedido de liberação à distância desta operação (null: só código e PIN).
  final RemoteReleaseAsk? remote;

  /// O que se escolhe na própria janela, logo abaixo da mensagem.
  final Widget? extra;

  @override
  State<ReleaseDialog> createState() => _ReleaseDialogState();
}

class _ReleaseDialogState extends State<ReleaseDialog> {
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _pinFocus = FocusNode();
  String? _error;
  bool _working = false;

  @override
  void dispose() {
    _code.dispose();
    _pin.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_working) return;
    setState(() => _working = true);
    final ok = await widget.onConfirm(_code.text, _pin.text);
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context, true);
      return;
    }
    final notice = widget.controller.notice;
    setState(() {
      _working = false;
      _error = notice == null ? null : '${notice.message} ${notice.action}';
      _pin.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PdvWindow(
      size: PdvWindowSize.compact,
      title: widget.title,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        // Folga entre os campos: o rótulo de cima não encosta no texto.
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.message, key: const Key('release-message')),
          ?widget.extra,
          if (widget.needsSupervisor) ...[
            const SizedBox(height: 8),
            Text(widget.supervisorHint, key: const Key('release-hint')),
            TextField(
              key: const Key('release-code'),
              controller: _code,
              autofocus: true,
              onSubmitted: (_) => _pinFocus.requestFocus(),
              decoration: const InputDecoration(labelText: 'Código do supervisor'),
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            ),
            TextField(
              key: const Key('release-pin'),
              controller: _pin,
              focusNode: _pinFocus,
              obscureText: true,
              onSubmitted: (_) => _confirm(),
              decoration: const InputDecoration(labelText: 'PIN do supervisor'),
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
            ),
            if (widget.remote != null)
              RemoteReleaseButton(controller: widget.controller, ask: () => widget.remote, onApproved: _confirm),
          ],
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, key: const Key('release-error'))),
        ],
      ),
      actions: [
        const KeysHint(),
        TextButton(key: const Key('release-back'), onPressed: () => Navigator.pop(context, false), child: const Text('Voltar')),
        FilledButton(
          key: const Key('release-confirm'),
          autofocus: !widget.needsSupervisor,
          onPressed: _working ? null : _confirm,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

/// Tira o item da venda ou diminui a quantidade para [quantityMilli]. Quem pode sozinho faz na hora;
/// senão, a janela pede o supervisor. Na redução, a quantidade final se escolhe na janela (um PIN só
/// para tirar várias). [apply] recebe quem liberou (null: não precisou) e a quantidade que fica.
Future<void> changeSaleItem(
  BuildContext context,
  PosController controller,
  CartLine line,
  ItemChange change, {
  int quantityMilli = 0,
  bool fixedQuantity = false,
  void Function(LocalUser? releasedBy, int quantityMilli)? apply,
}) async {
  void run(LocalUser? releasedBy, int quantity) {
    if (apply != null) return apply(releasedBy, quantity);
    if (change == ItemChange.remove) return controller.remove(line, releasedBy: releasedBy);
    controller.setQuantity(line, quantity, releasedBy: releasedBy);
  }

  if (!controller.itemNeedsRelease(change, line)) return run(null, quantityMilli);
  final before = line.quantityMilli;
  final name = line.product.name;
  final removing = change == ItemChange.remove;
  String text(int milli) => formatQuantity(milli, byWeight: line.product.soldByWeight);
  var quantity = quantityMilli;
  await showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => StatefulBuilder(
      builder: (_, setState) {
        final what = removing ? 'Excluir da venda: $name (${text(before)})' : 'Diminuir $name: de ${text(before)} para ${text(quantity)}';
        return ReleaseDialog(
          controller: controller,
          title: removing ? 'Excluir item da venda' : line.product.soldByWeight ? 'Diminuir peso' : 'Diminuir quantidade',
          message: '$what.',
          extra: removing || fixedQuantity
              ? null
              : Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 16,
                  children: [
                    IconButton.outlined(
                      key: const Key('reduce-less'),
                      tooltip: 'MENOS UM',
                      icon: const Icon(Icons.remove),
                      onPressed: quantity <= 1000 ? null : () => setState(() => quantity -= 1000),
                    ),
                    Text(formatMilli(quantity), key: const Key('reduce-quantity'), style: Theme.of(context).textTheme.headlineSmall),
                    IconButton.outlined(
                      key: const Key('reduce-more'),
                      tooltip: 'MAIS UM',
                      icon: const Icon(Icons.add),
                      onPressed: quantity + 1000 >= before ? null : () => setState(() => quantity += 1000),
                    ),
                  ],
                ),
          needsSupervisor: true,
          supervisorHint: controller.screen == 'self_service'
              ? 'No autoatendimento, tirar ou diminuir um item precisa do código e do PIN de um responsável da loja.'
              : 'Você não tem esta permissão: chame um supervisor para liberar.',
          confirmLabel: removing ? 'Excluir item' : 'Diminuir',
          remote: (permission: controller.itemPermission(change)!, description: releaseSummary(what), limitType: null, value: null),
          onConfirm: (code, pin) async {
            final chosen = quantity;
            final released = await controller.authorizeItemChange(change, code, pin);
            if (released == null) return false;
            run(released, chosen);
            return true;
          },
        );
      },
    ),
  );
}

/// "Limpar tela" (orçamento) ou "Cancelar venda" (caixa e autoatendimento) da venda em andamento.
Future<void> showDiscardCartDialog(BuildContext context, PosController controller) {
  final cart = controller.cart;
  final count = cart.lines.length;
  final what = controller.quoteMode ? 'o orçamento em andamento' : 'a venda em andamento';
  return showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => ReleaseDialog(
      controller: controller,
      title: controller.discardLabel,
      message: 'Descartar $what? ${count == 1 ? '1 item' : '$count itens'}, total ${formatCents(cart.totalCents)}. '
          'Os itens, o cliente e os pagamentos saem da tela.',
      needsSupervisor: controller.discardNeedsRelease,
      supervisorHint: controller.screen == 'self_service'
          ? 'No autoatendimento, o cancelamento precisa do código e do PIN de um responsável da loja.'
          : 'Você não tem esta permissão: chame um supervisor para liberar.',
      confirmLabel: controller.discardLabel,
      remote: (
        permission: controller.discardPermission,
        description: releaseSummary('${controller.discardLabel}: ${count == 1 ? '1 item' : '$count itens'}, total ${formatCents(cart.totalCents)}'),
        limitType: null,
        value: null,
      ),
      onConfirm: (code, pin) => controller.discardCart(supervisorCode: code, supervisorPin: pin),
    ),
  );
}

/// Liberação de um cadastro feito no PDV por quem não tem a permissão. Devolve o id de quem
/// liberou, ou null quando desistiu.
Future<String?> showRegistrationRelease(BuildContext context, PosController controller, {required String permission, required String what}) async {
  String? released;
  await showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => ReleaseDialog(
      controller: controller,
      title: 'Liberar o cadastro',
      message: 'Cadastrar $what no PDV precisa de liberação.',
      needsSupervisor: true,
      confirmLabel: 'Liberar',
      remote: (permission: permission, description: releaseSummary('Cadastro de $what no PDV'), limitType: null, value: null),
      onConfirm: (code, pin) async {
        released = (await controller.authorize(permission, code, pin))?.id;
        return released != null;
      },
    ),
  );
  return released;
}

/// Libera de uma vez os itens sem estoque que vieram dos orçamentos: código e PIN de quem tem
/// "Vender com estoque negativo".
Future<void> showStockReleaseDialog(BuildContext context, PosController controller) {
  final lines = controller.linesNeedingStockRelease;
  return showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => ReleaseDialog(
      controller: controller,
      title: 'Liberar estoque negativo',
      message: [
        'Estes itens deixam o estoque negativo e precisam de liberação:',
        for (final line in lines) '• ${line.product.name} (saldo ${line.product.stockMilli < 0 ? '-' : ''}${formatMilli(line.product.stockMilli.abs())})',
      ].join('\n'),
      needsSupervisor: true,
      supervisorHint: 'Quem tem "Vender com estoque negativo" digita o código e o PIN.',
      confirmLabel: 'Liberar',
      remote: (
        permission: 'sales.zero_stock_release',
        description: releaseSummary('Venda sem estoque: ${lines.map((line) => line.product.name).join(', ')}'),
        limitType: null,
        value: null,
      ),
      onConfirm: (code, pin) => controller.releasePendingStock(code, pin),
    ),
  );
}
