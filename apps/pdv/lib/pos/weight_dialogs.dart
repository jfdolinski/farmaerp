import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../local/local_database.dart';
import '../ui/caps.dart';
import '../ui/keys_hint.dart';
import '../ui/pdv_window.dart';
import 'cart.dart';
import 'focus_kit.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'pos_dialogs.dart' show ReleaseDialog, changeSaleItem;
import 'remote_release.dart';

/// Peso digitado sem vírgula: os números entram da direita para a esquerda, em gramas (350 vira 0,350 e
/// 1250 vira 1,250). Até 99,999 kg.
class WeightInputFormatter extends TextInputFormatter {
  const WeightInputFormatter();

  static const maxMilli = 99999;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final digits = newValue.text.replaceAll(RegExp(r'\D'), '').replaceFirst(RegExp(r'^0+'), '');
    if (digits.length > 5) return oldValue;
    final text = digits.isEmpty ? '' : weightDigits(int.parse(digits));
    return TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }
}

/// Pede o peso do produto e mostra o valor na hora. Nulo: a pessoa desistiu.
Future<int?> showWeightDialog(BuildContext context, SaleProduct product, {int? milli, int? unitPriceCents, bool changing = false}) => showDialog<int>(
  context: context,
  routeSettings: const RouteSettings(name: 'peso'),
  builder: (_) => _WeightDialog(product: product, milli: milli, unitPriceCents: unitPriceCents ?? product.priceCents, changing: changing),
);

class _WeightDialog extends StatefulWidget {
  const _WeightDialog({required this.product, required this.milli, required this.unitPriceCents, required this.changing});

  final SaleProduct product;
  final int? milli;
  final int? unitPriceCents;
  final bool changing;

  @override
  State<_WeightDialog> createState() => _WeightDialogState();
}

class _WeightDialogState extends State<_WeightDialog> {
  late final _weight = TextEditingController(text: widget.milli == null ? '' : weightDigits(widget.milli!));
  final _focus = FocusNode();
  bool _empty = false;

  int get _milli => parseMilli(_weight.text) ?? 0;

  @override
  void initState() {
    super.initState();
    selectAllText(_weight);
  }

  @override
  void dispose() {
    _weight.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _confirm() {
    if (_milli > 0) return Navigator.of(context).pop(_milli);
    setState(() => _empty = true);
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final price = widget.unitPriceCents;
    return PdvWindow(
      key: const Key('weight-dialog'),
      size: PdvWindowSize.compact,
      title: widget.changing ? 'Alterar peso' : 'Informe o peso',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          Text(widget.product.name, key: const Key('weight-product'), textAlign: TextAlign.center, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
          TextField(
            key: const Key('weight-field'),
            controller: _weight,
            focusNode: _focus,
            autofocus: true,
            textAlign: TextAlign.center,
            keyboardType: TextInputType.number,
            inputFormatters: const [WeightInputFormatter()],
            style: theme.textTheme.displayMedium?.copyWith(fontWeight: FontWeight.w700, fontFeatures: const [FontFeature.tabularFigures()]),
            decoration: InputDecoration(
              hintText: '0,000',
              suffixText: 'kg',
              helperText: 'Digite só os números: 350 vira 0,350 kg.',
              errorText: _empty && _milli == 0 ? 'Digite o peso do produto.' : null,
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _confirm(),
          ),
          if (price != null) ...[
            Text('${formatCents(price)} por kg', key: const Key('weight-price'), textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
            Text(
              formatCents(lineGrossCents(price, _milli)),
              key: const Key('weight-total'),
              textAlign: TextAlign.center,
              style: theme.textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w700),
            ),
          ],
        ],
      ),
      actions: [
        KeysHint(enter: widget.changing ? 'altera' : 'lança'),
        TextButton(key: const Key('weight-cancel'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
        FilledButton(key: const Key('weight-confirm'), onPressed: _confirm, child: Text(widget.changing ? 'Alterar' : 'Lançar')),
      ],
    );
  }
}

/// No autoatendimento quem digita é o cliente: um responsável da loja confere e confirma o peso.
Future<LocalUser?> _confirmWithResponsible(BuildContext context, PosController controller, SaleProduct product, int milli, int priceCents) async {
  final what = '${product.name}: ${formatWeight(milli)}, ${formatCents(lineGrossCents(priceCents, milli))}';
  LocalUser? released;
  controller.clearNotice();
  await showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'liberacao'),
    builder: (_) => ReleaseDialog(
      controller: controller,
      title: 'Confirmar o peso',
      message: '$what.',
      needsSupervisor: true,
      supervisorHint: 'Confira o peso na balança. O peso precisa do código e do PIN de um responsável da loja.',
      confirmLabel: 'Confirmar peso',
      remote: (permission: controller.itemPermission(ItemChange.weigh)!, description: releaseSummary('Peso de $what'), limitType: null, value: null),
      onConfirm: (code, pin) async {
        released = await controller.authorizeItemChange(ItemChange.weigh, code, pin);
        return released != null;
      },
    ),
  );
  return released;
}

/// Produto por peso lançado: pede o peso (e, no autoatendimento, a confirmação) e põe na venda.
Future<void> weighPending(BuildContext context, PosController controller) async {
  final pending = controller.pendingWeight;
  if (pending == null) return;
  final product = pending.product;
  final milli = await showWeightDialog(context, product, milli: pending.suggestedMilli);
  if (milli == null || !context.mounted) return controller.cancelWeight();
  LocalUser? released;
  if (controller.weightNeedsRelease) {
    released = await _confirmWithResponsible(context, controller, product, milli, product.priceCents!);
    if (released == null) return controller.cancelWeight();
  }
  controller.confirmWeight(milli, releasedBy: released);
}

/// Corrige o peso de um item da venda. Diminuir segue a permissão de diminuir a quantidade; aumentar, no
/// autoatendimento, pede a confirmação do responsável.
Future<void> changeLineWeight(BuildContext context, PosController controller, CartLine line) async {
  final before = line.quantityMilli;
  final milli = await showWeightDialog(context, line.product, milli: before, unitPriceCents: line.unitPriceCents, changing: true);
  if (milli == null || milli == before || !context.mounted) return;
  if (milli < before) {
    return changeSaleItem(context, controller, line, ItemChange.reduce, quantityMilli: milli, fixedQuantity: true);
  }
  LocalUser? released;
  if (controller.weightNeedsRelease) {
    released = await _confirmWithResponsible(context, controller, line.product, milli, line.unitPriceCents);
    if (released == null) return;
  }
  controller.setQuantity(line, milli, releasedBy: released);
}

/// Produtos vendidos por peso, uma página por subcategoria (frutas, legumes...), com a imagem e o nome.
/// Tocar no produto fecha a janela e pede o peso.
Future<void> showWeightProducts(BuildContext context, PosController controller) => showDialog<void>(
  context: context,
  routeSettings: const RouteSettings(name: 'produtos-por-peso'),
  builder: (_) => _WeightProductsDialog(controller: controller),
);

class _WeightProductsDialog extends StatefulWidget {
  const _WeightProductsDialog({required this.controller});

  final PosController controller;

  @override
  State<_WeightProductsDialog> createState() => _WeightProductsDialogState();
}

class _WeightProductsDialogState extends State<_WeightProductsDialog> {
  /// Produto sem subcategoria no cadastro.
  static const _others = 'Outros';

  late final Map<String, List<WeightProduct>> _pages;
  late String? _page;

  @override
  void initState() {
    super.initState();
    final pages = <String, List<WeightProduct>>{};
    for (final item in widget.controller.database.weightProducts) {
      (pages[item.subcategory ?? _others] ??= []).add(item);
    }
    // Quem não tem subcategoria fica na última página.
    final others = pages.remove(_others);
    _pages = {...pages, _others: ?others};
    final last = widget.controller.weightPage;
    _page = _pages.containsKey(last) ? last : _pages.keys.firstOrNull;
  }

  void _open(String page) => setState(() => widget.controller.weightPage = _page = page);

  void _pick(SaleProduct product) {
    Navigator.of(context).pop();
    widget.controller.pick(product);
  }

  @override
  Widget build(BuildContext context) {
    final items = _pages[_page] ?? const <WeightProduct>[];
    return PdvWindow(
      key: const Key('weight-products'),
      title: 'Produtos por peso',
      scroll: false,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final page in _pages.keys)
                ChoiceChip(
                  key: Key('weight-page-$page'),
                  label: Text(page),
                  labelStyle: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  selected: page == _page,
                  onSelected: (_) => _open(page),
                ),
            ],
          ),
          Expanded(
            child: items.isEmpty
                ? const Center(child: Text('Nenhum produto vendido por peso neste caixa.'))
                : GridView.builder(
                    key: PageStorageKey('weight-grid-$_page'),
                    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 200, mainAxisExtent: 224, crossAxisSpacing: 12, mainAxisSpacing: 12,
                    ),
                    itemCount: items.length,
                    itemBuilder: (context, index) => _WeightTile(
                      item: items[index],
                      controller: widget.controller,
                      onTap: () => _pick(items[index].product),
                    ),
                  ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fechar')),
      ],
    );
  }
}

class _WeightTile extends StatelessWidget {
  const _WeightTile({required this.item, required this.controller, required this.onTap});

  final WeightProduct item;
  final PosController controller;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final product = item.product;
    final image = controller.productImages?.file(item.imageId);
    final empty = Icon(Icons.shopping_basket_outlined, size: 56, color: theme.colorScheme.outline);
    return Card(
      key: Key('weight-product-${product.code}'),
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ColoredBox(
                color: Colors.white,
                child: image == null
                    ? empty
                    // O Catálogo guarda até 800 px: aqui basta o tamanho do quadro.
                    : Image.file(image, fit: BoxFit.contain, cacheHeight: 320, errorBuilder: (_, _, _) => empty),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 2),
              child: Text(
                product.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Text(
                product.priceCents == null ? 'Sem preço' : '${formatCents(product.priceCents!)} / kg',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
