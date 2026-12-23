import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/quiet_keyboard.dart';

/// Botão que abre e fecha o teclado da tela (Android). Aparece quando há um campo com o cursor, por
/// cima de tudo (janelas também), e pode ser arrastado para onde não atrapalhar; o lugar fica guardado
/// no aparelho. Com o teclado aberto, sobe para não ficar escondido.
class KeyboardButton extends StatefulWidget {
  const KeyboardButton({super.key, required this.keyboard, required this.child, this.savedPlace, this.onPlace});

  final QuietKeyboard keyboard;
  final Widget child;

  /// Lugar guardado: "x;y", de 0 a 1 em cada direção.
  final String? savedPlace;
  final ValueChanged<String>? onPlace;

  static const size = 56.0;

  @override
  State<KeyboardButton> createState() => _KeyboardButtonState();
}

class _KeyboardButtonState extends State<KeyboardButton> {
  /// Sem lugar guardado: encostado à direita, no meio da altura.
  late Offset _place = _read(widget.savedPlace) ?? const Offset(1, 0.5);
  double _inset = 0;

  static Offset? _read(String? text) {
    final parts = (text ?? '').split(';').map(double.tryParse).toList();
    if (parts.length != 2 || parts.any((p) => p == null || !p.isFinite)) return null;
    return Offset(parts[0]!.clamp(0, 1), parts[1]!.clamp(0, 1));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    // Estava aberto e sumiu: a pessoa fechou pelo próprio Android.
    if (_inset > 0 && inset == 0 && widget.keyboard.open.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.keyboard.closed());
    }
    _inset = inset;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final room = Size(math.max(0, box.maxWidth - KeyboardButton.size), math.max(0, box.maxHeight - KeyboardButton.size));
      final lowest = math.max(0.0, room.height - _inset);
      return Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          ListenableBuilder(
            listenable: Listenable.merge([widget.keyboard.hasField, widget.keyboard.open]),
            builder: (context, _) {
              final open = widget.keyboard.open.value;
              if (!open && !widget.keyboard.hasField.value) return const SizedBox.shrink();
              final colors = Theme.of(context).colorScheme;
              return Positioned(
                left: _place.dx * room.width,
                top: math.min(_place.dy * room.height, lowest),
                // Faz parte do campo: tocar aqui não tira o cursor dele.
                child: TextFieldTapRegion(
                  child: Semantics(
                    button: true,
                    label: open ? 'Esconder o teclado' : 'Mostrar o teclado',
                    child: GestureDetector(
                      key: const Key('keyboard-button'),
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.keyboard.toggle,
                      onPanUpdate: (drag) => setState(() {
                        if (room.width <= 0 || room.height <= 0) return;
                        _place = Offset(
                          (_place.dx + drag.delta.dx / room.width).clamp(0, 1),
                          (_place.dy + drag.delta.dy / room.height).clamp(0, 1),
                        );
                      }),
                      onPanEnd: (_) => widget.onPlace?.call('${_place.dx.toStringAsFixed(3)};${_place.dy.toStringAsFixed(3)}'),
                      child: Container(
                        width: KeyboardButton.size,
                        height: KeyboardButton.size,
                        decoration: BoxDecoration(
                          color: open ? colors.primary : colors.inverseSurface.withValues(alpha: 0.85),
                          shape: BoxShape.circle,
                          boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 8, offset: Offset(0, 2))],
                        ),
                        child: Icon(
                          open ? Icons.keyboard_hide : Icons.keyboard,
                          size: 28,
                          color: open ? colors.onPrimary : colors.onInverseSurface,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      );
    },
  );
}
