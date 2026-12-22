import 'package:flutter/material.dart' as material;
import 'package:flutter/widgets.dart';

import 'caps.dart';

/// Detalhe do item na venda: o texto de sempre e, depois, os alertas (promoção, estoque negativo,
/// liberações, controlado) invertidos, letra branca em fundo preto, para o operador não deixar
/// passar. Cada alerta é um trecho próprio, que quebra a linha como o resto do texto.
class LineDetail extends StatelessWidget {
  const LineDetail({super.key, required this.parts, this.alerts = const []});

  final List<String> parts;
  final List<String> alerts;

  /// Cor do alerta (fixa: preto e branco em qualquer tema).
  static const alertStyle = TextStyle(color: Color(0xFFFFFFFF), backgroundColor: Color(0xFF000000), fontWeight: FontWeight.w600);

  @override
  Widget build(BuildContext context) {
    final plain = caps(parts.join(' · '));
    return material.Text.rich(
      TextSpan(children: [
        TextSpan(text: plain),
        for (final alert in alerts) ...[
          const TextSpan(text: ' '),
          // Espaços sem quebra nas pontas: o fundo preto não encosta na letra.
          TextSpan(text: '\u00A0${caps(alert)}\u00A0', style: alertStyle),
        ],
      ]),
    );
  }
}
