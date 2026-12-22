import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'pdv_motion.dart';
import 'pdv_theme.dart';

/// Carrinho de mercado (aramado) em marca d'água atrás dos itens da venda: some com a venda vazia,
/// aparece com o primeiro produto e ganha uma caixinha colorida e bem apagada por item, que cai no
/// cesto com um balanço curto. Enche até [maxBoxes]; a venda continua depois disso.
///
/// A conta é pelo número de itens, não pelos eventos: o PDV reaberto com uma venda em andamento já
/// mostra o carrinho cheio, sem animar. Só desenho: não recebe toque nem aparece para o leitor de tela.
class CartWatermark extends StatefulWidget {
  const CartWatermark({super.key, required this.count});

  /// Itens da venda.
  final int count;

  /// Caixinhas que cabem no cesto (4 camadas de 6).
  static const maxBoxes = 24;

  @override
  State<CartWatermark> createState() => _CartWatermarkState();
}

class _CartWatermarkState extends State<CartWatermark> with SingleTickerProviderStateMixin {
  /// Queda das caixinhas novas (as de [_from] em diante); 1 = todas no lugar.
  late final AnimationController _drop = AnimationController(vsync: this, value: 1);

  /// Primeira caixinha que está caindo.
  int _from = 0;

  static const _fall = Duration(milliseconds: 550);

  @override
  void didUpdateWidget(CartWatermark old) {
    super.didUpdateWidget(old);
    final before = math.min(old.count, CartWatermark.maxBoxes);
    final now = math.min(widget.count, CartWatermark.maxBoxes);
    if (now > before && !PdvMotion.off(context)) {
      // Caixinhas novas caem uma depois da outra (quando entram várias de uma vez, como no orçamento).
      _from = before;
      final extra = PdvMotion.stagger * (now - before - 1);
      _drop.duration = _fall + extra;
      _drop.forward(from: 0);
    } else if (now < before || PdvMotion.off(context)) {
      _drop.value = 1;
    }
  }

  @override
  void dispose() {
    _drop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final count = math.min(widget.count, CartWatermark.maxBoxes);
    return IgnorePointer(
      child: ExcludeSemantics(
        child: AnimatedOpacity(
          opacity: widget.count > 0 ? 1 : 0,
          duration: PdvMotion.of(context, PdvMotion.normal),
          child: RepaintBoundary(
            child: CustomPaint(
              key: const Key('cart-watermark'),
              painter: CartWatermarkPainter(
                boxes: widget.count > 0 ? count : 0,
                from: _from,
                drop: _drop,
                fallMs: _fall.inMilliseconds,
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
  }
}

/// Desenho do carrinho (coordenadas de 300 x 250, como no exemplo aprovado) e das caixinhas.
class CartWatermarkPainter extends CustomPainter {
  CartWatermarkPainter({required this.boxes, required this.from, required this.drop, required this.fallMs})
    : super(repaint: drop);

  /// Caixinhas no cesto.
  final int boxes;

  /// Primeira caixinha que está caindo.
  final int from;
  final Animation<double> drop;
  final int fallMs;

  /// Cinza da marca d'água.
  static const ink = PdvColors.inkSoft;

  /// Cores das caixinhas, em rodízio, bem apagadas.
  static const palette = [
    Color(0xFF378ADD),
    Color(0xFFD85A30),
    Color(0xFF1D9E75),
    Color(0xFFBA7517),
    Color(0xFF7F77DD),
    Color(0xFFD4537E),
  ];

  /// Largura, altura e canto de cada formato de caixinha, em rodízio.
  static const shapes = [(30.0, 20.0, 4.0), (20.0, 28.0, 3.0), (36.0, 15.0, 7.0), (17.0, 17.0, 8.0), (24.0, 24.0, 12.0)];

  /// Onde a caixinha [index] assenta no cesto.
  static Rect boxRect(int index) {
    final (w, h, _) = shapes[index % shapes.length];
    final column = index % 6;
    final layer = index ~/ 6;
    return Rect.fromLTWH(84 + column * 26 + (layer % 2) * 10, 160 - layer * 22 - h, w, h);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (boxes == 0) return;
    final scale = math.min(size.width / 300, size.height / 250);
    canvas
      ..save()
      ..translate(size.width - 300 * scale, size.height - 250 * scale)
      ..scale(scale);
    final total = drop.value * (fallMs + PdvMotion.stagger.inMilliseconds * math.max(boxes - from - 1, 0));
    for (var i = 0; i < boxes; i += 1) {
      var t = 1.0;
      if (i >= from && drop.value < 1) {
        final start = (i - from) * PdvMotion.stagger.inMilliseconds;
        t = ((total - start) / fallMs).clamp(0.0, 1.0);
      }
      if (t == 0) continue;
      final rect = boxRect(i).shift(Offset(0, -150 * (1 - Curves.easeOutBack.transform(t))));
      final (_, _, radius) = shapes[i % shapes.length];
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(radius)),
        Paint()..color = palette[i % palette.length].withValues(alpha: 0.22 * math.min(t * 2, 1)),
      );
    }
    final line = Paint()
      ..color = ink.withValues(alpha: 0.26)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final thin = Paint()
      ..color = ink.withValues(alpha: 0.18)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    // Alça.
    canvas.drawPath(
      Path()
        ..moveTo(14, 34)
        ..lineTo(44, 34)
        ..quadraticBezierTo(52, 34, 54, 42)
        ..lineTo(60, 64),
      line,
    );
    // Grade do cesto.
    for (final (x1, y1, x2, y2) in const [
      (66.0, 88.0, 277.0, 88.0),
      (71.0, 112.0, 272.0, 112.0),
      (76.0, 136.0, 267.0, 136.0),
      (104.0, 64.0, 112.0, 166.0),
      (148.0, 64.0, 152.0, 166.0),
      (192.0, 64.0, 192.0, 166.0),
      (236.0, 64.0, 230.0, 166.0),
    ]) {
      canvas.drawLine(Offset(x1, y1), Offset(x2, y2), thin);
    }
    // Cesto.
    canvas.drawPath(
      Path()
        ..moveTo(60, 64)
        ..lineTo(282, 64)
        ..lineTo(262, 158)
        ..quadraticBezierTo(260, 166, 252, 166)
        ..lineTo(86, 166)
        ..quadraticBezierTo(78, 166, 76, 158)
        ..close(),
      line,
    );
    // Chassi e rodas.
    canvas.drawPath(
      Path()
        ..moveTo(80, 166)
        ..lineTo(92, 200)
        ..lineTo(246, 200),
      line,
    );
    canvas
      ..drawCircle(const Offset(104, 222), 15, line)
      ..drawCircle(const Offset(232, 222), 15, line)
      ..restore();
  }

  @override
  bool shouldRepaint(CartWatermarkPainter old) => old.boxes != boxes || old.from != from || old.drop != drop;
}
