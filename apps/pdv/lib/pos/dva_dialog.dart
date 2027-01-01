import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../ui/caps.dart';
import '../ui/enter_form.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_window.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'sale_dva.dart';

/// Desconto DVA (Menu): um item ou a nota toda, qual é o concorrente e quanto ele cobra. O caixa calcula
/// a diferença para o nosso preço, já com os outros descontos, e reserva a verba da loja. Só com internet.
Future<void> showDvaDialog(BuildContext context, PosController controller) {
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'desconto-dva'), builder: (_) => _DvaDialog(controller: controller));
}

class _DvaDialog extends StatefulWidget {
  const _DvaDialog({required this.controller});

  final PosController controller;

  @override
  State<_DvaDialog> createState() => _DvaDialogState();
}

class _DvaDialogState extends State<_DvaDialog> {
  final _price = TextEditingController();
  final _amount = TextEditingController();
  final _priceFocus = FocusNode();
  DvaOptions? _options;
  bool _loading = true;
  bool _whole = false;
  String? _productId;
  DvaCompetitor? _competitor;
  String? _error;

  PosController get _controller => widget.controller;

  /// Produtos da venda que podem ter DVA, sem repetir o que está em mais de um item.
  late final Map<String, String> _products = {
    for (final line in _controller.cart.lines)
      if (_controller.cart.dvaQuantityOf(line.product.id) > 0) line.product.id: line.product.name,
  };

  @override
  void initState() {
    super.initState();
    if (_products.length == 1) _productId = _products.keys.single;
    _load();
  }

  Future<void> _load() async {
    final options = await _controller.loadDva();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _options = options;
      if (options == null) _error = _noticeText;
      final competitors = options?.competitors ?? const [];
      _competitor = competitors.where((item) => item.id == _competitor?.id).firstOrNull ?? (competitors.length == 1 ? competitors.single : null);
    });
    if (_competitor != null && (_whole || _productId != null)) _priceFocus.requestFocus();
  }

  String? get _noticeText {
    final notice = _controller.notice;
    return notice == null ? null : '${notice.message} ${notice.action}';
  }

  @override
  void dispose() {
    _price.dispose();
    _amount.dispose();
    _priceFocus.dispose();
    super.dispose();
  }

  String? get _target => _whole ? null : _productId;
  bool get _chosen => _whole || _productId != null;
  int get _ourCents => _controller.cart.dvaBaseCents(_target);
  int? get _priceCents => parseCents(_price.text);

  /// Diferença para o concorrente: até onde o DVA pode ir.
  int? get _difference {
    final price = _priceCents;
    if (!_chosen || price == null || price == 0) return null;
    return _ourCents - (_whole ? price : lineGrossCents(price, _controller.cart.dvaQuantityOf(_productId!)));
  }

  /// O que a verba e o máximo por venda ainda cobrem, contando o lançamento que este vai trocar.
  int get _coveredCents => (_options?.availableCents ?? 0) + (_controller.cart.dvaOf(_target)?.reservedCents ?? 0);

  /// Mudou a comparação: o DVA volta a ser a diferença inteira, ou o que a verba cobre.
  void _suggest() {
    final difference = _difference;
    final covered = _coveredCents;
    final cents = difference == null || difference <= 0 ? 0 : (difference < covered ? difference : covered);
    setState(() {
      _error = null;
      _amount.text = cents == 0 ? '' : formatCents(cents).substring(3);
    });
  }

  /// O que falta ou impede; vazio quando dá para lançar.
  String? get _problem {
    if (!_chosen) return 'Escolha o produto.';
    if (_competitor == null) return 'Escolha o concorrente.';
    final difference = _difference;
    if (difference == null) return _whole ? 'Informe o total da compra no concorrente.' : 'Informe o preço no concorrente.';
    if (difference <= 0) return 'O concorrente não está mais barato que o nosso preço.';
    if (_coveredCents == 0) return 'A verba da loja ou o máximo por venda já foi todo usado.';
    final amount = parseCents(_amount.text);
    if (amount == null || amount == 0) return 'Informe o valor do DVA.';
    if (amount > difference) return 'O DVA vai só até ${formatCents(difference)}, a diferença para o concorrente.';
    if (amount > _coveredCents) return 'A verba só cobre ${formatCents(_coveredCents)} nesta venda.';
    return null;
  }

  Future<void> _confirm() async {
    final problem = _problem;
    if (problem != null) return setState(() => _error = problem);
    if (_controller.busy) return;
    final ok = await _controller.applyDva(
      productId: _target,
      competitor: _competitor!,
      competitorPriceCents: _priceCents!,
      amountCents: parseCents(_amount.text)!,
    );
    if (!mounted) return;
    if (ok) return Navigator.pop(context);
    setState(() => _error = _noticeText);
    // O saldo pode ter mudado em outro caixa: mostra o de agora.
    final options = await _controller.loadDva();
    if (mounted && options != null) setState(() => _options = options);
  }

  void _remove(SaleDva dva) {
    _controller.removeDva(dva.productId);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final options = _options;
    final cart = _controller.cart;
    final busy = _controller.busy;
    final ready = options != null && options.competitors.isNotEmpty;
    final difference = _difference;
    final strong = Theme.of(context).textTheme.titleMedium;
    return PdvWindow(
      size: PdvWindowSize.compact,
      title: 'Desconto DVA',
      subtitle: 'Cobre o preço do concorrente com a verba da loja',
      content: EnterForm(
        onSubmit: _confirm,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_loading) const Text('Buscando a verba e os concorrentes da loja...'),
            for (final dva in cart.dvas)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${dva.wholeSale ? 'Nota toda' : _products[dva.productId] ?? 'Produto'}: DVA de '
                      '${formatCents(cart.dvaAmounts.firstWhere((part) => identical(part.dva, dva)).cents)} (${dva.competitorName})',
                    ),
                  ),
                  TextButton(
                    key: Key('dva-remove-${dva.productId ?? 'sale'}'),
                    onPressed: busy ? null : () => _remove(dva),
                    child: const Text('Tirar'),
                  ),
                ],
              ),
            if (options != null && options.competitors.isEmpty)
              const Text('Nenhum concorrente cadastrado nesta loja. Cadastre na retaguarda, em Descontos, aba DVA.', key: Key('dva-none')),
            if (ready) ...[
              SegmentedButton<bool>(
                key: const Key('dva-scope'),
                segments: const [
                  ButtonSegment(value: false, icon: Icon(Icons.medication_outlined), label: Text('Um item')),
                  ButtonSegment(value: true, icon: Icon(Icons.receipt_long), label: Text('A nota toda')),
                ],
                selected: {_whole},
                onSelectionChanged: (value) {
                  _whole = value.single;
                  _price.clear();
                  _suggest();
                },
              ),
              if (!_whole)
                DropdownButtonFormField<String>(
                  key: const Key('dva-product'),
                  initialValue: _productId,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Produto'),
                  items: [
                    for (final product in _products.entries)
                      DropdownMenuItem(value: product.key, child: Text(product.value, overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (value) {
                    _productId = value;
                    _suggest();
                  },
                ),
              DropdownButtonFormField<String>(
                key: const Key('dva-competitor'),
                initialValue: _competitor?.id,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Concorrente'),
                items: [for (final item in options.competitors) DropdownMenuItem(value: item.id, child: Text(item.name))],
                onChanged: (value) => setState(() {
                  _error = null;
                  _competitor = options.competitors.firstWhere((item) => item.id == value);
                }),
              ),
              TextField(
                key: const Key('dva-price'),
                controller: _price,
                focusNode: _priceFocus,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: _whole ? 'Total da compra no concorrente (R\$)' : 'Preço da unidade no concorrente (R\$)'),
                onChanged: (_) => _suggest(),
              ),
              if (_chosen)
                Text(
                  _whole
                      ? 'Nosso total, já com os descontos: ${formatCents(_ourCents)}'
                      : 'Nosso preço, já com os descontos: ${formatCents(_ourCents)} (quantidade ${formatMilli(cart.dvaQuantityOf(_productId!))})',
                  key: const Key('dva-ours'),
                ),
              if (_whole) const Text('Sem a taxa de entrega e sem os itens do PBM. Se os produtos mudarem, o DVA sai e é lançado de novo.'),
              if (difference != null && difference > 0) Text('Diferença: ${formatCents(difference)}', key: const Key('dva-difference'), style: strong),
              TextField(
                key: const Key('dva-amount'),
                controller: _amount,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'Valor do DVA (R\$)'),
                onChanged: (_) => setState(() => _error = null),
              ),
              Text(
                'Verba da loja no mês: ${formatCents(options.remainingCents)}'
                '${options.maxPerSaleCents == null ? '' : '. Máximo por venda: ${formatCents(options.maxPerSaleCents!)}'}',
                key: const Key('dva-remaining'),
              ),
            ],
            if (_error != null) Text('⚠ ${_error!}', key: const Key('dva-error')),
          ],
        ),
      ),
      actions: [
        const KeysHint(),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        if (ready)
          FilledButton(
            key: const Key('dva-confirm'),
            onPressed: busy ? null : _confirm,
            child: Text(busy ? 'Reservando...' : 'Lançar DVA'),
          ),
      ],
    );
  }
}
