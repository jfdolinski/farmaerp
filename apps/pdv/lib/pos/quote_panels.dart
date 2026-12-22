import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../customers/contacts_dialog.dart';
import '../customers/edit_dialog.dart';
import 'delivery_dialog.dart';
import 'display_settings.dart';

import '../face/face_widgets.dart';
import '../ui/caps.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_window.dart';
import '../ui/pdv_theme.dart';
import 'cart_savings.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart';

/// Vendedor da venda ou do orçamento: pedido a cada novo atendimento (código, e o PIN se a filial
/// exigir). Identificado, mostra o nome e deixa trocar.
class SellerPanel extends StatefulWidget {
  const SellerPanel({super.key, required this.controller, required this.onIdentified, this.focusNode});

  final PosController controller;
  final VoidCallback onIdentified;

  /// Campo do código (a tela põe o cursor nele a cada venda ou orçamento novo).
  final FocusNode? focusNode;

  @override
  State<SellerPanel> createState() => _SellerPanelState();
}

class _SellerPanelState extends State<SellerPanel> {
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

  Future<void> _confirm() async {
    final ok = await widget.controller.identifySeller(_code.text, _pin.text);
    _pin.clear();
    if (ok) {
      _code.clear();
      widget.onIdentified();
    } else if (mounted) {
      final pinRequired = widget.controller.database.sellerPinRequired;
      final node = pinRequired && _code.text.trim().isNotEmpty ? _pinFocus : widget.focusNode;
      node?.requestFocus();
      if (node == widget.focusNode) selectAllText(_code);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final seller = controller.seller;
    // Identificado, o vendedor aparece no cabeçalho do cartão de finalização (SaleHeader).
    if (seller != null) return const SizedBox.shrink();
    final pinRequired = controller.database.sellerPinRequired;
    // Vendedor lido no cupom de conferência (V42) com PIN na filial: o código já vem e o cursor vai ao PIN.
    if (controller.takePendingSellerCode() case final code?) {
      _code.text = code;
      _pin.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pinFocus.requestFocus();
      });
    }
    final scheme = Theme.of(context).colorScheme;
    // Campos e botão com a mesma altura, rótulo sempre em cima do campo (não encosta no título).
    const fieldStyle = TextStyle(fontSize: 22, fontWeight: FontWeight.w600, letterSpacing: 1.5);
    const fieldPadding = EdgeInsets.symmetric(horizontal: 14, vertical: 16);
    return Card(
      key: const Key('seller-panel'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.badge_outlined, color: scheme.primary, size: 26),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    controller.quoteMode ? 'Novo orçamento: quem está atendendo?' : 'Nova venda: quem atendeu o cliente?',
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, height: 1.25),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    key: const Key('seller-code'),
                    controller: _code,
                    focusNode: widget.focusNode,
                    autofocus: widget.focusNode == null,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    style: fieldStyle,
                    decoration: const InputDecoration(
                      labelText: 'Código do vendedor',
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      contentPadding: fieldPadding,
                    ),
                    onSubmitted: (_) => pinRequired ? _pinFocus.requestFocus() : _confirm(),
                  ),
                ),
                if (pinRequired) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      key: const Key('seller-pin'),
                      controller: _pin,
                      focusNode: _pinFocus,
                      obscureText: true,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                      style: fieldStyle,
                      decoration: const InputDecoration(
                        labelText: 'PIN',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        contentPadding: fieldPadding,
                      ),
                      onSubmitted: (_) => _confirm(),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FaceApproveButton(
                    controller: widget.controller,
                    onApproved: (code) {
                      _code.text = code;
                      _pin.clear();
                      _confirm();
                    },
                  ),
                ],
                const SizedBox(width: 12),
                SizedBox(
                  height: 58,
                  child: FilledButton.icon(
                    key: const Key('seller-confirm'),
                    onPressed: controller.busy ? null : _confirm,
                    icon: const Icon(Icons.check),
                    label: const Text('Confirmar'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Painel lateral do terminal de orçamento: cliente, total, plaquinha e cupom.
/// Cabeçalho do cartão de finalização: o tipo do terminal (Caixa, Orçamento, Autoatendimento) e o
/// vendedor identificado, no tom do terminal, para reconhecer de longe no balcão.
class SaleHeader extends StatelessWidget {
  const SaleHeader({super.key, required this.controller, this.compact = false});

  final PosController controller;

  /// No pagamento: uma linha só, para sobrar espaço (sem o "Trocar"; voltando aos itens, ele volta).
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final kind = TerminalKind.of(controller.database.terminalProfile);
    final seller = controller.seller;
    final scheme = Theme.of(context).colorScheme;
    final onTone = scheme.onPrimary;
    if (compact) {
      return Container(
        key: const Key('sale-header'),
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(PdvShape.button)),
        child: Row(
          key: Key('terminal-band-${kind.code}'),
          children: [
            Icon(kind.icon, color: onTone, size: 16),
            const SizedBox(width: 6),
            Text(kind.label, style: TextStyle(color: onTone, fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: 1)),
            const SizedBox(width: 12),
            if (seller != null)
              Expanded(
                key: const Key('seller-band'),
                child: Text(
                  seller.name,
                  key: const Key('seller-name'),
                  textAlign: TextAlign.right,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: onTone, fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
          ],
        ),
      );
    }
    return Container(
      key: const Key('sale-header'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(PdvShape.button), boxShadow: PdvShape.shadow),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            key: Key('terminal-band-${kind.code}'),
            children: [
              Icon(kind.icon, color: onTone, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  kind.label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: onTone, fontSize: 16, fontWeight: FontWeight.w900, letterSpacing: 3),
                ),
              ),
            ],
          ),
          if (seller != null) ...[
            Divider(height: 16, color: onTone.withValues(alpha: 0.3)),
            PdvAppear(
              key: ValueKey(seller.id),
              offset: const Offset(0, -6),
              child: Row(
                key: const Key('seller-band'),
                children: [
                  Icon(Icons.badge_outlined, color: onTone, size: 28),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          controller.database.fixedSellerId == null ? 'Vendedor · código ${seller.code}' : 'Vendedor padrão do terminal',
                          style: TextStyle(color: onTone.withValues(alpha: 0.8), fontSize: 13),
                        ),
                        Text(
                          seller.name,
                          key: const Key('seller-name'),
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: onTone, fontSize: 20, fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                  if (controller.database.fixedSellerId == null)
                    TextButton(
                      key: const Key('seller-change'),
                      style: TextButton.styleFrom(foregroundColor: onTone),
                      onPressed: controller.changeSeller,
                      child: const Text('Trocar'),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class QuotePanel extends StatefulWidget {
  const QuotePanel({super.key, required this.controller, this.dialog});

  final PosController controller;
  final void Function(Future<void> Function() open)? dialog;

  @override
  State<QuotePanel> createState() => _QuotePanelState();
}

class _QuotePanelState extends State<QuotePanel> {
  final _card = TextEditingController();
  bool _print = true;
  CompletedSale? _seen;

  @override
  void initState() {
    super.initState();
    _seen = widget.controller.lastQuote;
    widget.controller.addListener(_onChange);
  }

  // Com controlado, o orçamento termina depois da receita: a plaquinha limpa quando ele sai.
  void _onChange() {
    final last = widget.controller.lastQuote;
    if (identical(last, _seen)) return;
    _seen = last;
    _card.clear();
    if (mounted) setState(() => _print = true);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChange);
    _card.dispose();
    super.dispose();
  }

  Future<void> _finish() async {
    final text = _card.text.trim();
    final ok = await widget.controller.finishQuote(
      cardNumber: text.isEmpty ? null : int.tryParse(text) ?? 0,
      printCoupon: _print,
    );
    if (ok) {
      _card.clear();
      setState(() => _print = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final cart = controller.cart;
    final last = controller.lastQuote;
    final noCard = _card.text.trim().isEmpty;
    final cards = controller.database.quoteCards;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SaleHeader(controller: controller),
            if (cart.customer == null)
              OutlinedButton.icon(
                key: const Key('identify-customer'),
                onPressed: controller.customers == null
                    ? null
                    : () => (widget.dialog ?? (open) => open())(() => showCustomerDialog(context, controller)),
                icon: const Icon(Icons.person_search),
                label: const Text('Identificar cliente (F4)'),
              )
            else
              ListTile(
                key: const Key('customer-name'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.person),
                title: Text(cart.customer!.name),
                subtitle: Text(
                  [
                    'Código ${cart.customer!.code}',
                    if (cart.customer!.abcCurve != null) 'Curva ${cart.customer!.abcCurve}',
                    ?cart.customer!.documentMasked,
                    if (cart.customer!.agreements.isNotEmpty)
                      'Convênio: ${cart.customer!.agreements.map((a) => a['name']).join(', ')}',
                  ].join(' · '),
                ),
                trailing: IconButtonTheme(
                  // Quatro atalhos no espaço de três: o nome do cliente não perde largura.
                  data: IconButtonThemeData(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(36, 36),
                      padding: EdgeInsets.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                  child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      key: const Key('customer-history-open'),
                      tooltip: 'HISTÓRICO DE COMPRAS',
                      icon: const Icon(Icons.receipt_long),
                      onPressed: controller.customers == null
                          ? null
                          : () => (widget.dialog ?? (open) => open())(() => showCustomerHistoryDialog(context, controller)),
                    ),
                    IconButton(
                      key: const Key('customer-edit-open'),
                      tooltip: 'EDITAR CADASTRO',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: controller.customers == null
                          ? null
                          : () => (widget.dialog ?? (open) => open())(() => showCustomerEditDialog(context, controller, customerId: cart.customer!.id)),
                    ),
                    IconButton(
                      key: const Key('customer-contacts-open'),
                      tooltip: 'ENDEREÇOS E TELEFONES',
                      icon: const Icon(Icons.home_work_outlined),
                      onPressed: controller.customers == null
                          ? null
                          : () => (widget.dialog ?? (open) => open())(() => showCustomerContactsDialog(context, controller,
                              customerId: cart.customer!.id, name: cart.customer!.name)),
                    ),
                    IconButton(tooltip: 'TIRAR O CLIENTE', icon: const Icon(Icons.close), onPressed: controller.clearCustomer),
                  ],
                ),
                ),
              ),
            const SizedBox(height: 8),
            Text('${cart.lines.length} ${cart.lines.length == 1 ? 'item' : 'itens'}'),
            CartSavings(cart: cart),
            Text('Total', style: Theme.of(context).textTheme.titleMedium),
            PdvAppear(
              key: ValueKey(cart.totalCents),
              offset: const Offset(0, 6),
              duration: PdvMotion.fast,
              child: Text(
              formatCents(cart.totalCents),
              key: const Key('total'),
              style: Theme.of(context).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.bold),
            ),
            ),
            const SizedBox(height: 12),
            NumberField(
              key: const Key('quote-card'),
              controller: _card,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
              decoration: InputDecoration(
                labelText: 'Plaquinha (número do cartão, opcional)',
                helperText: cards == null ? null : '${cards.length} plaquinhas ligadas nesta loja',
                // Com plaquinhas cadastradas, a lista para escolher.
                suffixIcon: cards == null || cards.isEmpty
                    ? null
                    : IconButton(
                        key: const Key('quote-card-pick'),
                        tooltip: 'Escolher a plaquinha',
                        icon: const Icon(Icons.style_outlined),
                        onPressed: () async {
                          final picked = await showQuoteCardPicker(context, cards);
                          if (picked == null) return;
                          _card.text = '$picked';
                          setState(() {});
                        },
                      ),
              ),
              onChanged: (_) => setState(() {}),
            ),
            CheckboxListTile(
              key: const Key('quote-print'),
              contentPadding: EdgeInsets.zero,
              value: _print || noCard,
              onChanged: noCard ? null : (value) => setState(() => _print = value ?? true),
              title: Text(noCard ? 'Imprimir o cupom (sem plaquinha, o cupom sai sempre)' : 'Imprimir o cupom'),
            ),
            if (controller.linesNeedingStockRelease.isNotEmpty)
              OutlinedButton.icon(
                key: const Key('stock-release-open'),
                onPressed: controller.busy
                    ? null
                    : () => (widget.dialog ?? (open) => open())(() => showStockReleaseDialog(context, controller)),
                icon: const Icon(Icons.inventory_2_outlined),
                label: Text('Liberar estoque negativo (${controller.linesNeedingStockRelease.length})'),
              ),
            // Entrega do orçamento (F5): vai junto para o caixa.
            if (cart.delivery != null)
              ListTile(
                key: const Key('cart-delivery'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.local_shipping),
                title: Text(cart.delivery!.summary),
                trailing: IconButton(
                  key: const Key('delivery-edit'),
                  tooltip: 'MUDAR A ENTREGA',
                  icon: const Icon(Icons.edit),
                  onPressed: controller.busy ? null : () => (widget.dialog ?? (open) => open())(() => showDeliveryDialog(context, controller)),
                ),
              )
            else if (controller.canDeliver)
              OutlinedButton.icon(
                key: const Key('delivery-open'),
                onPressed: controller.busy ? null : () => (widget.dialog ?? (open) => open())(() => showDeliveryDialog(context, controller)),
                icon: const Icon(Icons.local_shipping_outlined),
                label: const Text('Entrega (F5)'),
              ),
            FilledButton.icon(
              key: const Key('quote-finish'),
              onPressed: cart.isEmpty || controller.busy ? null : _finish,
              icon: const Icon(Icons.assignment_turned_in),
              label: const Text('Concluir orçamento'),
            ),
            if (!cart.isEmpty)
              OutlinedButton.icon(
                key: const Key('discard-cart'),
                onPressed: controller.busy ? null : () => (widget.dialog ?? (open) => open())(() => showDiscardCartDialog(context, controller)),
                icon: const Icon(Icons.cleaning_services),
                label: Text(controller.discardLabel),
              ),
            if (last != null) ...[
              const SizedBox(height: 16),
              const Divider(),
              Text('Último orçamento: ${last.code} · ${formatCents(last.totalCents)}'),
              TextButton.icon(
                key: const Key('reprint'),
                onPressed: controller.busy ? null : controller.reprint,
                icon: const Icon(Icons.print),
                label: const Text('Reimprimir o cupom'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Caixa: puxa o orçamento pela plaquinha ou pelo código do cupom, ou escolhe na lista dos pendentes
/// da loja (com internet). Mostra os itens de cada um antes de puxar.
Future<void> showQuoteLookup(BuildContext context, PosController controller) {
  controller.clearNotice();
  return showDialog<void>(context: context, builder: (_) => _QuoteLookupDialog(controller: controller));
}

class _QuoteLookupDialog extends StatefulWidget {
  const _QuoteLookupDialog({required this.controller});

  final PosController controller;

  @override
  State<_QuoteLookupDialog> createState() => _QuoteLookupDialogState();
}

class _QuoteLookupDialogState extends State<_QuoteLookupDialog> {
  final _key = TextEditingController();
  List<Map<String, dynamic>>? _pending;
  bool _loading = true;
  int _highlight = 0;

  /// Orçamentos marcados para juntar, na ordem em que foram marcados (o primeiro manda no cliente).
  final _selected = <String>[];

  Future<void> _merge() async {
    if (_selected.length < 2) return;
    final navigator = Navigator.of(context);
    final ok = await widget.controller.loadQuotes(List.of(_selected));
    if (ok) navigator.pop();
  }

  /// Pendentes que combinam com o que foi digitado (plaquinha, código, vendedor ou cliente).
  List<Map<String, dynamic>> get _filtered {
    final words = _key.text.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    final all = _pending ?? const [];
    if (words.isEmpty) return all;
    return [
      for (final quote in all)
        if (words.every((word) => [quote['card_number'], quote['code'], quote['seller_name'], quote['customer_name']]
            .whereType<Object>()
            .any((value) => '$value'.toLowerCase().contains(word))))
          quote,
    ];
  }

  /// Enter: plaquinha ou código digitado inteiro vai direto; senão, o marcado na lista.
  void _submit() {
    final text = _key.text.trim();
    final filtered = _filtered;
    if (RegExp(r'^\d{1,4}$').hasMatch(text) || RegExp(r'^[Oo]\d+-\d{6,}$').hasMatch(text) || RegExp(r'^[Ff]\d{6,}$').hasMatch(text) ||
        filtered.isEmpty) {
      _load(text);
    } else {
      _load(filtered[_highlight.clamp(0, filtered.length - 1)]['code'] as String);
    }
  }

  @override
  void initState() {
    super.initState();
    widget.controller.pendingQuotes().then((list) {
      if (mounted) {
        setState(() {
          _pending = list;
          _loading = false;
        });
      }
    });
  }

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  Future<void> _load(String key) async {
    if (key.trim().isEmpty) return;
    final navigator = Navigator.of(context);
    final ok = await widget.controller.loadQuote(key);
    if (ok) navigator.pop();
  }

  String _time(String? value) {
    final date = DateTime.tryParse(value ?? '')?.toLocal();
    if (date == null) return '';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(date.day)}/${two(date.month)} ${two(date.hour)}:${two(date.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final notice = controller.notice;
        final pending = _filtered;
        return PdvWindow(
          key: const Key('quote-lookup'),
          title: 'Puxar orçamento',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (notice != null)
                Container(
                  key: const Key('quote-lookup-notice'),
                  padding: const EdgeInsets.all(8),
                  margin: const EdgeInsets.only(bottom: 8),
                  color: Theme.of(context).colorScheme.errorContainer,
                  child: Text('${notice.message} ${notice.action}'),
                ),
              Row(
                children: [
                  Expanded(
                    child: SuggestionKeys(
                      onMove: (step) {
                        if (pending.isEmpty) return;
                        setState(() => _highlight = (_highlight + step).clamp(0, pending.length - 1));
                      },
                      onClose: () => Navigator.of(context).pop(),
                      child: TextField(
                        key: const Key('quote-key'),
                        controller: _key,
                        autofocus: true,
                        decoration: const InputDecoration(
                          labelText: 'Plaquinha, código do cupom ou do Flow, vendedor ou cliente',
                          helperText: 'A lista filtra enquanto digita; Enter puxa o marcado.',
                        ),
                        onChanged: (_) => setState(() => _highlight = 0),
                        onSubmitted: (_) => _submit(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const Key('quote-load'),
                    onPressed: controller.busy ? null : _submit,
                    child: const Text('Puxar'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _selected.isEmpty
                          ? 'Para juntar orçamentos numa venda, marque dois ou mais na lista.'
                          : 'Marcados: ${_selected.join(', ')}. O cliente é o do primeiro marcado que tiver cliente.',
                      key: const Key('quote-merge-hint'),
                    ),
                  ),
                  OutlinedButton(
                    key: const Key('quote-merge'),
                    onPressed: controller.busy || _selected.length < 2 ? null : _merge,
                    child: Text('Juntar selecionados (${_selected.length})'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text('Pendentes da loja', style: Theme.of(context).textTheme.titleSmall),
              if (_loading) const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator()),
              if (!_loading && _pending != null && pending.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(_key.text.trim().isEmpty ? 'Nenhum orçamento aberto.' : 'Nenhum pendente combina com o que foi digitado.'),
                ),
              if (!_loading && _pending == null)
                const Padding(padding: EdgeInsets.all(8), child: Text('Sem a lista agora: busque pela plaquinha ou pelo cupom.')),
              if (pending.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final (index, quote) in pending.indexed)
                        ListTile(
                          key: Key('quote-${quote['code']}'),
                          selected: index == _highlight,
                          selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
                          leading: Text(quote['card_number'] == null ? '—' : '${quote['card_number']}',
                              style: Theme.of(context).textTheme.titleLarge),
                          title: Text('${quote['code']} · ${formatCents(((quote['total'] as num) * 100).round())}'),
                          subtitle: Text([
                            if (quote['source'] == 'flow')
                              'Pedido do Flow · ${quote['fulfillment'] == 'delivery' ? 'entrega' : 'retirada'}'
                                  '${quote['prepaid'] == true ? ' · já pago' : ''}',
                            if (quote['seller_name'] != null) 'Vendedor: ${quote['seller_name']}',
                            if (quote['customer_name'] != null) 'Cliente: ${quote['customer_name']}',
                            '${quote['item_count']} ${quote['item_count'] == 1 ? 'item' : 'itens'}',
                            _time(quote['quoted_at'] as String?),
                          ].join(' · ')),
                          onTap: controller.busy ? null : () => _load(quote['code'] as String),
                          trailing: Checkbox(
                            key: Key('quote-pick-${quote['code']}'),
                            value: _selected.contains(quote['code']),
                            onChanged: controller.busy
                                ? null
                                : (value) => setState(() {
                                    final code = quote['code'] as String;
                                    if (value ?? false) {
                                      if (!_selected.contains(code)) _selected.add(code);
                                    } else {
                                      _selected.remove(code);
                                    }
                                  }),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
          actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar'))],
        );
      },
    );
  }
}

/// Lista das plaquinhas ligadas da loja, para escolher a do orçamento.
Future<int?> showQuoteCardPicker(BuildContext context, List<({int number, String? label})> cards) {
  return showDialog<int>(
    context: context,
    builder: (context) => PdvWindow(
      key: const Key('quote-card-picker'),
      title: 'Escolher a plaquinha',
      size: PdvWindowSize.compact,
      content: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final card in cards)
            ActionChip(
              key: Key('quote-card-${card.number}'),
              label: Text(card.label == null ? '${card.number}' : '${card.number} · ${card.label}'),
              onPressed: () => Navigator.of(context).pop(card.number),
            ),
        ],
      ),
    ),
  );
}
