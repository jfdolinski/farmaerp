import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'pdv_motion.dart';
import 'pdv_theme.dart';

/// Destaque do botão principal (Pagamento, Lançar pagamento): um brilho discreto percorre a borda em
/// volta do botão, sem parar (uma volta a cada [period]). Parado e sem o brilho quando [active] é falso
/// (botão desligado) ou quando o sistema pediu para não animar (MediaQuery.disableAnimations): aí o
/// relógio da animação nem roda.
class GlowBorder extends StatefulWidget {
  const GlowBorder({
    super.key,
    required this.child,
    this.active = true,
    this.color,
    this.radius = PdvShape.button,
    this.width = 2.5,
    this.period = const Duration(milliseconds: 2600),
  });

  final Widget child;

  /// Anima só com o botão ligado.
  final bool active;

  /// Cor do brilho; sem ela, a do texto do botão preenchido (clara no tom forte, escura no claro).
  final Color? color;

  /// Raio dos cantos, o mesmo do botão.
  final double radius;

  /// Espessura do brilho na borda.
  final double width;

  /// Tempo de uma volta inteira.
  final Duration period;

  @override
  State<GlowBorder> createState() => _GlowBorderState();
}

class _GlowBorderState extends State<GlowBorder> with SingleTickerProviderStateMixin {
  late final AnimationController _spin = AnimationController(vsync: this, duration: widget.period);

  void _sync() {
    final run = widget.active && !PdvMotion.off(context);
    if (run && !_spin.isAnimating) {
      _spin.repeat();
    } else if (!run && _spin.isAnimating) {
      _spin.stop();
      _spin.value = 0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(GlowBorder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.period != widget.period) {
      _spin.duration = widget.period;
      if (_spin.isAnimating) _spin.repeat();
    }
    _sync();
  }

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = widget.color ?? theme.colorScheme.onPrimary;
    // Só o botão repinta a cada quadro, não o painel em volta. Sem a folga de toque em volta do
    // botão (tablet), o brilho fica bem na borda que aparece.
    return RepaintBoundary(
      child: CustomPaint(
        key: const Key('glow-border'),
        foregroundPainter: _spin.isAnimating
            ? _GlowPainter(progress: _spin, color: color, radius: widget.radius, width: widget.width)
            : null,
        child: Theme(
          data: theme.copyWith(materialTapTargetSize: MaterialTapTargetSize.shrinkWrap),
          child: widget.child,
        ),
      ),
    );
  }
}

/// Arco de luz que gira em volta do retângulo arredondado: some nas pontas e é mais forte no meio.
class _GlowPainter extends CustomPainter {
  _GlowPainter({required this.progress, required this.color, required this.radius, required this.width})
      : super(repaint: progress);

  final Animation<double> progress;
  final Color color;
  final double radius;
  final double width;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final shape = RRect.fromRectAndRadius(rect.deflate(width / 2), Radius.circular(math.max(0, radius - width / 2)));
    final shader = SweepGradient(
      colors: [
        color.withValues(alpha: 0),
        color.withValues(alpha: 0),
        color.withValues(alpha: 0.75),
        color.withValues(alpha: 0),
      ],
      stops: const [0, 0.72, 0.9, 1],
      transform: GradientRotation(progress.value * 2 * math.pi),
    ).createShader(rect);
    // Um halo suave por baixo e a linha fina por cima.
    canvas.drawRRect(
      shape,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = width * 2
        ..shader = shader
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    canvas.drawRRect(
      shape,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..shader = shader,
    );
  }

  @override
  bool shouldRepaint(_GlowPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color || oldDelegate.radius != radius || oldDelegate.width != width;
}
