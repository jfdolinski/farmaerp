import 'package:flutter/material.dart';

/// Cor da lucratividade do item: uma bolinha, sem número (o custo e a margem não aparecem na tela).
/// Cada cor tem também um símbolo próprio, para quem não distingue as cores; os símbolos são neutros de
/// propósito (nada de seta, certo ou errado), porque o cliente pode ver a tela.
/// [band]: 'blue', 'green', 'yellow', 'red' ou 'black'; null não desenha nada.
class ProfitDot extends StatelessWidget {
  const ProfitDot({super.key, required this.band, this.size = 16});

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
        child: CustomPaint(painter: ProfitSymbolPainter(band!)),
      ),
    );
  }
}

/// Símbolo de cada cor da lucratividade: azul, ponto; verde, traço em pé; amarelo, traço deitado;
/// vermelho, traço inclinado; preto, anel.
class ProfitSymbolPainter extends CustomPainter {
  const ProfitSymbolPainter(this.band);

  final String band;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final reach = size.shortestSide * 0.29;
    final paint = Paint()
      ..color = band == 'yellow' ? const Color(0xFF000000) : const Color(0xFFFFFFFF)
      ..strokeWidth = size.shortestSide * 0.16
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    switch (band) {
      case 'blue':
        canvas.drawCircle(center, size.shortestSide * 0.2, paint..style = PaintingStyle.fill);
      case 'green':
        canvas.drawLine(center.translate(0, -reach), center.translate(0, reach), paint);
      case 'yellow':
        canvas.drawLine(center.translate(-reach, 0), center.translate(reach, 0), paint);
      case 'red':
        canvas.drawLine(center.translate(-reach * 0.75, reach * 0.75), center.translate(reach * 0.75, -reach * 0.75), paint);
      case 'black':
        canvas.drawCircle(center, reach * 0.85, paint..strokeWidth = size.shortestSide * 0.11);
    }
  }

  @override
  bool shouldRepaint(ProfitSymbolPainter old) => old.band != band;
}
