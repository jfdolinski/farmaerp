import 'package:flutter/material.dart';

/// Cor da lucratividade do item: uma bolinha, sem número (o custo e a margem não aparecem na tela).
/// [band]: 'blue', 'green', 'yellow', 'red' ou 'black'; null não desenha nada.
class ProfitDot extends StatelessWidget {
  const ProfitDot({super.key, required this.band, this.size = 12});

  final String? band;
  final double size;

  static const colors = <String, Color>{
    'blue': Color(0xFF1E6FD9),
    'green': Color(0xFF2E9E4F),
    'yellow': Color(0xFFF2C200),
    'red': Color(0xFFD93025),
    'black': Color(0xFF000000),
  };

  /// Nome da cor para o leitor de tela (a cor sozinha não diz nada a quem não a enxerga).
  static const names = <String, String>{
    'blue': 'azul',
    'green': 'verde',
    'yellow': 'amarelo',
    'red': 'vermelho',
    'black': 'preto',
  };

  @override
  Widget build(BuildContext context) {
    final color = colors[band];
    if (color == null) return const SizedBox.shrink();
    return Semantics(
      label: 'Lucratividade: ${names[band]}',
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          // Contorno: a bolinha amarela ou preta não some no fundo claro ou escuro.
          border: Border.all(color: Theme.of(context).colorScheme.outline, width: 1),
        ),
      ),
    );
  }
}
