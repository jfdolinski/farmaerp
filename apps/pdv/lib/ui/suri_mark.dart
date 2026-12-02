import 'package:flutter/material.dart';

/// Marca do Suri na tela de entrada: o suricato de sentinela e o nome, em claro sobre a cor do
/// terminal ou a imagem da plataforma.
class SuriMark extends StatelessWidget {
  const SuriMark({super.key});

  static const color = Color(0xFFFFF8F0);
  static const _shadow = [Shadow(color: Color(0x59000000), blurRadius: 8, offset: Offset(0, 1))];

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Suri',
    excludeSemantics: true,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Image.asset('assets/brand/suri_figure.png', height: 44, filterQuality: FilterQuality.medium),
        const SizedBox(width: 10),
        const Text(
          'suri',
          style: TextStyle(
            fontFamily: 'Outfit',
            fontWeight: FontWeight.w300,
            fontSize: 32,
            height: 1,
            letterSpacing: 3.2,
            color: color,
            shadows: _shadow,
          ),
        ),
      ],
    ),
  );
}
