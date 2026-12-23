import 'package:flutter/material.dart';

/// O PDV até a borda da tela no Android, inclusive na área da câmera frontal: as telas não sabem do
/// recorte e não deixam margem para ele. A altura do teclado continua valendo.
class EdgeToEdge extends StatelessWidget {
  const EdgeToEdge({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      padding: EdgeInsets.zero,
      viewPadding: EdgeInsets.zero,
      systemGestureInsets: EdgeInsets.zero,
      displayFeatures: const [],
    ),
    child: child,
  );
}
