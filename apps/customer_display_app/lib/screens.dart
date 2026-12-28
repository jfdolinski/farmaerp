import 'dart:math' as math;

import 'package:barcode/barcode.dart';
import 'package:customer_display/customer_display.dart';
import 'package:flutter/material.dart';

import 'errors.dart';
import 'format.dart';
import 'update.dart';

/// As mesmas cores do PDV.
abstract final class Tones {
  static const ink = Color(0xFF1C2430);
  static const inkSoft = Color(0xFF4A5563);
  static const paper = Color(0xFFEEF1F4);
  static const surface = Color(0xFFFFFFFF);
  static const line = Color(0xFFCCD3DB);
  static const ok = Color(0xFF1E7A46);
  static const wait = Color(0xFFF2B705);
  static const error = Color(0xFFB3261E);
  /// Texto discreto sobre a tela escura.
  static const faint = Color(0xFF9AA5B1);
  static const cream = Color(0xFFFFF8F0);
  /// Verde claro da economia, legível sobre a tela escura.
  static const savings = Color(0xFF7BE0A1);
}

const _figures = [FontFeature.tabularFigures()];

/// Caixa sem venda: a marca e a situação do caixa em destaque; a loja e a versão, discretas, no rodapé.
class IdleScreen extends StatelessWidget {
  const IdleScreen({super.key, required this.store, required this.cashier, this.updater, this.version = '', this.bar});

  final String store;
  final CashierStatus cashier;

  /// Atualização pronta para instalar (null sem nenhuma).
  final AppUpdater? updater;
  final String version;

  /// O que o cliente pode fazer (CPF e saldos).
  final Widget? bar;

  @override
  Widget build(BuildContext context) => _Dark(
    store: store,
    version: version,
    bar: bar,
    children: [
      const _Mark(size: 120),
      const SizedBox(height: 48),
      _Status(cashier: cashier),
      if (updater case final update?) ...[
        const SizedBox(height: 40),
        const Text('Atualização pronta', textAlign: TextAlign.center, style: TextStyle(color: Tones.cream, fontSize: 22)),
        if (update.error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '${error.message} ${error.action} (${error.code})',
              key: const Key('update-error'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Tones.cream, fontSize: 18),
            ),
          ),
        const SizedBox(height: 12),
        FilledButton(
          key: const Key('update-install'),
          style: FilledButton.styleFrom(
            backgroundColor: Tones.surface,
            foregroundColor: Tones.ink,
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 18),
            textStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
          ),
          onPressed: update.installing ? null : update.install,
          child: Text(update.installing ? 'Atualizando…' : 'Atualizar'),
        ),
      ],
    ],
  );
}

/// Situação do caixa, para ver de longe.
class _Status extends StatelessWidget {
  const _Status({required this.cashier});

  final CashierStatus cashier;

  @override
  Widget build(BuildContext context) {
    final (text, background, color) = switch (cashier) {
      CashierStatus.open => ('Caixa aberto', Tones.ok, Tones.surface),
      CashierStatus.blocked => ('Aguarde um momento', Tones.wait, Tones.ink),
      CashierStatus.closed => ('Caixa fechado.\nProcure outro caixa.', Tones.error, Tones.surface),
    };
    return Container(
      key: const Key('idle-cashier'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(16)),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(color: color, fontSize: 44, height: 1.2, fontWeight: FontWeight.w700),
      ),
    );
  }
}

/// Venda concluída.
class DoneScreen extends StatelessWidget {
  const DoneScreen({super.key, required this.state, this.version = ''});

  final DisplayState state;
  final String version;

  @override
  Widget build(BuildContext context) => _Dark(
    version: version,
    children: [
      const Text(
        'Obrigado pela compra!',
        textAlign: TextAlign.center,
        style: TextStyle(color: Tones.cream, fontSize: 52, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 24),
      Text('Total ${money(state.totalCents)}', style: const TextStyle(color: Tones.cream, fontSize: 32)),
      if (state.changeCents > 0) ...[
        const SizedBox(height: 12),
        Text('Seu troco ${money(state.changeCents)}', key: const Key('done-change'), style: const TextStyle(color: Tones.cream, fontSize: 32)),
      ],
      const SizedBox(height: 40),
      const _Mark(),
    ],
  );
}

/// Sem caixa: pareamento ou reconexão. [onPair] nulo esconde o botão.
class WaitingScreen extends StatelessWidget {
  const WaitingScreen({super.key, required this.unpaired, required this.pairing, this.error, this.onPair, this.version = ''});

  final bool unpaired;
  final bool pairing;
  final DisplayError? error;
  final VoidCallback? onPair;
  final String version;

  @override
  Widget build(BuildContext context) => _Dark(
    version: version,
    children: [
      const _Mark(),
      const SizedBox(height: 36),
      Text(
        pairing
            ? 'Conectando ao caixa…'
            : unpaired
            ? 'Conecte este tablet ao caixa'
            : 'Procurando o caixa…',
        key: const Key('waiting-status'),
        textAlign: TextAlign.center,
        style: const TextStyle(color: Tones.cream, fontSize: 32, fontWeight: FontWeight.w600),
      ),
      if (unpaired && !pairing) ...[
        const SizedBox(height: 12),
        const Text(
          'No caixa, abra "Tela do cliente" e toque em "Vincular tablet".',
          textAlign: TextAlign.center,
          style: TextStyle(color: Tones.cream, fontSize: 20),
        ),
      ],
      if (error != null) ...[
        const SizedBox(height: 20),
        Container(
          key: const Key('waiting-error'),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: Tones.surface, borderRadius: BorderRadius.circular(8)),
          child: Text(
            '${error!.message} ${error!.action} (${error!.code})',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Tones.error, fontSize: 18),
          ),
        ),
      ],
      if (onPair != null && !pairing) ...[
        const SizedBox(height: 28),
        FilledButton(
          key: const Key('waiting-pair'),
          style: FilledButton.styleFrom(
            backgroundColor: Tones.surface,
            foregroundColor: Tones.ink,
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 18),
            textStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
          ),
          onPressed: onPair,
          child: const Text('Ler o código do caixa'),
        ),
      ],
    ],
  );
}

/// Pagamento por Pix: o QR Code grande para o cliente ler no app do banco, com o valor e quem recebe.
/// O mesmo texto que o caixa mostra; o caixa é quem confere o comprovante.
class PixScreen extends StatelessWidget {
  const PixScreen({super.key, required this.state, this.bar});

  final DisplayState state;
  final Widget? bar;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final side = (math.min(screen.width, screen.height) * 0.5).clamp(200.0, 440.0);
    return _Dark(
      store: state.store,
      bar: bar,
      children: [
        const Text('Pague com Pix', style: TextStyle(color: Tones.cream, fontSize: 30, fontWeight: FontWeight.w700)),
        const SizedBox(height: 20),
        Container(
          key: const Key('pix-qr'),
          color: Colors.white,
          padding: const EdgeInsets.all(16),
          child: CustomPaint(size: Size.square(side), painter: _QrPainter(state.pixCode)),
        ),
        const SizedBox(height: 20),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            money(state.pixCents),
            key: const Key('pix-value'),
            style: const TextStyle(color: Tones.cream, fontSize: 48, fontWeight: FontWeight.w700, fontFeatures: _figures),
          ),
        ),
        if (state.pixReceiver.isNotEmpty)
          Text('Para ${state.pixReceiver}', key: const Key('pix-receiver'), style: const TextStyle(color: Tones.faint, fontSize: 20)),
        const SizedBox(height: 16),
        const Text(
          'Abra o app do seu banco, escolha pagar com Pix e leia o QR Code.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Tones.cream, fontSize: 20),
        ),
      ],
    );
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.text);

  final String text;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black
      ..isAntiAlias = false;
    for (final element in Barcode.qrCode().make(text, width: size.width, height: size.height, drawText: false)) {
      if (element is BarcodeBar && element.black) {
        canvas.drawRect(Rect.fromLTWH(element.left, element.top, element.width, element.height), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.text != text;
}

/// Venda aberta e pagamento: itens e valores, lado a lado no tablet deitado e um sobre o outro em pé.
class SaleScreen extends StatelessWidget {
  const SaleScreen({super.key, required this.state, this.bar});

  final DisplayState state;

  /// O que o cliente pode fazer: no painel escuro, junto do total.
  final Widget? bar;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final items = ColoredBox(
        color: Tones.paper,
        child: _Items(store: state.store, items: state.items),
      );
      final totals = _Totals(state: state);
      if (box.maxWidth >= 720) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: items),
            SizedBox(
              width: (box.maxWidth * 0.36).clamp(280, 460).toDouble(),
              child: ColoredBox(
                color: Tones.ink,
                child: Column(children: [Expanded(child: totals), ?bar]),
              ),
            ),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: items),
          ConstrainedBox(constraints: BoxConstraints(maxHeight: box.maxHeight * 0.5), child: totals),
          ?bar,
        ],
      );
    },
  );
}

class _Items extends StatefulWidget {
  const _Items({required this.store, required this.items});

  final String store;
  final List<DisplayItem> items;

  @override
  State<_Items> createState() => _ItemsState();
}

class _ItemsState extends State<_Items> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _toEnd();
  }

  @override
  void didUpdateWidget(_Items old) {
    super.didUpdateWidget(old);
    if (widget.items.length > old.items.length) _toEnd();
  }

  /// O item que acabou de passar fica à vista. Duas vezes: a lista só mede o fim quando chega perto.
  void _toEnd([int times = 2]) => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted || !_scroll.hasClients) return;
    _scroll.jumpTo(_scroll.position.maxScrollExtent);
    if (times > 1) {
      _toEnd(times - 1);
      WidgetsBinding.instance.scheduleFrame();
    }
  });

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (widget.store.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 20, 28, 12),
          child: Text(
            widget.store,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Tones.inkSoft, fontSize: 20, fontWeight: FontWeight.w600),
          ),
        ),
      Expanded(
        child: ListView.separated(
          key: const Key('sale-items'),
          controller: _scroll,
          padding: const EdgeInsets.fromLTRB(28, 0, 28, 20),
          itemCount: widget.items.length,
          separatorBuilder: (_, _) => const Divider(height: 1, color: Tones.line),
          itemBuilder: (_, index) => _Item(item: widget.items[index], last: index == widget.items.length - 1),
        ),
      ),
    ],
  );
}

class _Item extends StatelessWidget {
  const _Item({required this.item, required this.last});

  final DisplayItem item;
  final bool last;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 14),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Tones.ink, fontSize: 22, height: 1.2, fontWeight: last ? FontWeight.w700 : FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Text(
                '${quantity(item.quantityMilli, byWeight: item.byWeight)} × ${money(item.unitCents)}',
                style: const TextStyle(color: Tones.inkSoft, fontSize: 18, fontFeatures: _figures),
              ),
              if (item.discountCents > 0)
                Text(
                  'Desconto de ${money(item.discountCents)}',
                  style: const TextStyle(color: Tones.ok, fontSize: 18, fontFeatures: _figures),
                ),
            ],
          ),
        ),
        const SizedBox(width: 20),
        // Numa tela estreita, o valor diminui em vez de cortar.
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.35),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              money(item.totalCents),
              style: const TextStyle(color: Tones.ink, fontSize: 22, fontWeight: FontWeight.w600, fontFeatures: _figures),
            ),
          ),
        ),
      ],
    ),
  );
}

class _Totals extends StatelessWidget {
  const _Totals({required this.state});

  final DisplayState state;

  @override
  Widget build(BuildContext context) {
    final paying = state.phase == DisplayPhase.paying;
    return ColoredBox(
      color: Tones.ink,
      child: SingleChildScrollView(
        reverse: true,
        padding: const EdgeInsets.all(28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Com desconto: a soma sem os descontos e, logo abaixo, a economia em destaque.
            if (state.discountCents > 0) ...[
              _Line('Subtotal', state.subtotalCents),
              _Savings(state.discountCents),
              const SizedBox(height: 12),
            ],
            const Text('Total', style: TextStyle(color: Tones.cream, fontSize: 22)),
            FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: Text(
                money(state.totalCents),
                key: const Key('sale-total'),
                style: const TextStyle(color: Tones.cream, fontSize: 60, height: 1.15, fontWeight: FontWeight.w700, fontFeatures: _figures),
              ),
            ),
            if (paying || state.payments.isNotEmpty) ...[
              const Padding(padding: EdgeInsets.symmetric(vertical: 16), child: Divider(height: 1, color: Tones.inkSoft)),
              for (final payment in state.payments) _Line(payment.label, payment.cents),
              if (state.remainingCents > 0) _Line('Falta pagar', state.remainingCents, strong: true),
              if (state.changeCents > 0) _Line('Seu troco', state.changeCents, strong: true),
            ],
          ],
        ),
      ),
    );
  }
}

/// Quanto o cliente economizou nesta venda: maior e em verde, numa faixa própria.
class _Savings extends StatelessWidget {
  const _Savings(this.cents);

  final int cents;

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(color: Tones.savings, fontSize: 28, fontWeight: FontWeight.w700, fontFeatures: _figures);
    return Container(
      key: const Key('sale-savings'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Tones.savings.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Tones.savings.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          const Icon(Icons.savings_outlined, color: Tones.savings, size: 30),
          const SizedBox(width: 10),
          const Expanded(child: Text('Você economizou', maxLines: 2, overflow: TextOverflow.ellipsis, style: style)),
          const SizedBox(width: 12),
          Flexible(
            child: FittedBox(fit: BoxFit.scaleDown, child: Text(money(cents), key: const Key('sale-savings-value'), style: style)),
          ),
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.cents, {this.strong = false});

  final String label;
  final int cents;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      color: Tones.cream,
      fontSize: strong ? 26 : 20,
      fontWeight: strong ? FontWeight.w700 : FontWeight.w400,
      fontFeatures: _figures,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis, style: style)),
          const SizedBox(width: 12),
          Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: Text(money(cents), style: style))),
        ],
      ),
    );
  }
}

class _Dark extends StatelessWidget {
  const _Dark({required this.children, this.store = '', this.version = '', this.bar});

  final List<Widget> children;
  final String store;
  final String version;
  final Widget? bar;

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(color: Tones.faint, fontSize: 14);
    return ColoredBox(
      color: Tones.ink,
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Column(mainAxisSize: MainAxisSize.min, children: children),
                ),
              ),
            ),
          ),
          ?bar,
          if (store.isNotEmpty || version.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(store, key: const Key('idle-store'), maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
                  ),
                  if (version.isNotEmpty) Text('Versão $version', key: const Key('app-version'), style: style),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _Mark extends StatelessWidget {
  const _Mark({this.size = 44});

  /// Altura da figura; o nome acompanha.
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Suri',
    excludeSemantics: true,
    child: FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset('assets/suri_figure.png', height: size, fit: BoxFit.contain, filterQuality: FilterQuality.medium),
          SizedBox(width: size * 0.23),
          Text(
            'suri',
            style: TextStyle(
              fontFamily: 'Outfit',
              fontWeight: FontWeight.w300,
              fontSize: size * 0.73,
              height: 1,
              letterSpacing: size * 0.073,
              color: Tones.cream,
            ),
          ),
        ],
      ),
    ),
  );
}
