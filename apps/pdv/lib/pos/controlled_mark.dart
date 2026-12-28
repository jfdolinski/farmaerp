import 'package:flutter/material.dart';

import '../ui/caps.dart' show caps;
import '../ui/pdv_theme.dart';
import 'cart.dart';

/// Situação da receita do controlado na linha.
enum ControlledMarkState {
  /// Só avisa que é controlado (busca, consulta, anotação de compra): ainda não há venda.
  info,

  /// Falta a receita, ou ela foi liberada sem lote e os dados do SNGPC estão pendentes.
  missing,

  /// Receita e lote lançados (ou venda já feita).
  ok,
}

/// Ícone de controlado na linha do produto, igual em todas as telas do PDV: laranja quando falta a
/// receita, verde quando está tudo certo e neutro onde ainda não há venda. Um selo no canto diz o mesmo
/// sem depender da cor: "!" quando falta e "✓" quando está certo.
class ControlledMark extends StatelessWidget {
  const ControlledMark({super.key, required this.controlledClass, this.state = ControlledMarkState.info, this.sngpcPending = false, this.size = 20});

  /// Ícone para a linha da venda (null quando o produto não é controlado).
  static ControlledMark? forLine(CartLine line, {Key? key}) {
    final controlledClass = line.product.controlledClass;
    if (controlledClass == null) return null;
    final release = line.controlled;
    return ControlledMark(
      key: key,
      controlledClass: controlledClass,
      state: release == null || release.isPending ? ControlledMarkState.missing : ControlledMarkState.ok,
      sngpcPending: release?.isPending ?? false,
    );
  }

  /// Ícone para item que vem da central (consulta de vendas, devolução): na venda, verde com o lote
  /// do SNGPC e laranja sem ele; no orçamento, só o aviso. Null quando não é controlado.
  static ControlledMark? forSoldItem(String? controlledClass, {required bool sale, required bool hasBatch, Key? key}) {
    if (controlledClass == null) return null;
    return ControlledMark(
      key: key,
      controlledClass: controlledClass,
      state: !sale ? ControlledMarkState.info : (hasBatch ? ControlledMarkState.ok : ControlledMarkState.missing),
      sngpcPending: sale && !hasBatch,
      size: 16,
    );
  }

  static const orange = Color(0xFFE8710A);

  final String controlledClass;
  final ControlledMarkState state;

  /// Liberado sem saldo em lote: a receita foi vista, mas os dados do SNGPC ficam para a retaguarda.
  final bool sngpcPending;
  final double size;

  Color get color => switch (state) {
    ControlledMarkState.info => PdvColors.inkSoft,
    ControlledMarkState.missing => orange,
    ControlledMarkState.ok => PdvColors.ok,
  };

  String get message {
    final label = switch (controlledClass) {
      'antimicrobial' => 'Antimicrobiano',
      '' => 'Controlado',
      _ => 'Controlado (lista $controlledClass)',
    };
    return switch (state) {
      ControlledMarkState.info => label,
      ControlledMarkState.missing => sngpcPending ? '$label: liberado sem lote, dados do SNGPC pendentes' : '$label: falta a receita',
      ControlledMarkState.ok => '$label: receita e lote lançados',
    };
  }

  @override
  Widget build(BuildContext context) => Tooltip(
    message: caps(message),
    child: Semantics(
      label: message,
      child: state == ControlledMarkState.info
          ? Icon(Icons.medication, size: size, color: color)
          : CustomPaint(
              foregroundPainter: ControlledBadgePainter(ok: state == ControlledMarkState.ok, color: color),
              // Espaço para o selo ao lado do ícone, sem cobrir o desenho.
              child: Padding(
                padding: EdgeInsets.only(right: size * 0.35),
                child: Icon(Icons.medication, size: size, color: color),
              ),
            ),
    ),
  );
}

/// Selo redondo no canto de baixo, à direita, com "✓" ou "!".
class ControlledBadgePainter extends CustomPainter {
  const ControlledBadgePainter({required this.ok, required this.color});

  final bool ok;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = size.height * 0.32;
    final center = Offset(size.width - radius, size.height - radius);
    canvas
      ..drawCircle(center, radius + 1, Paint()..color = PdvColors.surface)
      ..drawCircle(center, radius, Paint()..color = color);
    final stroke = Paint()
      ..color = PdvColors.surface
      ..strokeWidth = radius * 0.36
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    Offset at(double x, double y) => center.translate(x * radius, y * radius);
    if (ok) {
      final path = Path()
        ..moveTo(at(-0.48, 0.02).dx, at(-0.48, 0.02).dy)
        ..lineTo(at(-0.12, 0.38).dx, at(-0.12, 0.38).dy)
        ..lineTo(at(0.5, -0.36).dx, at(0.5, -0.36).dy);
      canvas.drawPath(path, stroke);
    } else {
      canvas
        ..drawLine(at(0, -0.56), at(0, 0.08), stroke)
        ..drawCircle(at(0, 0.54), radius * 0.2, Paint()..color = PdvColors.surface);
    }
  }

  @override
  bool shouldRepaint(ControlledBadgePainter old) => old.ok != ok || old.color != color;
}
