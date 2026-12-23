import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/widgets.dart';

/// Cabe o PDV em tela pequena (notebook 1366×768, monitor 1280×720): abaixo de [designSize], o
/// PDV inteiro (com as janelas e os avisos) é montado como se a tela tivesse esse tamanho e depois
/// reduzido por igual até caber. As telas ficam um pouco menores, mas com o mesmo arranjo das telas
/// grandes, sem tabela espremida nem botão cortado. Tela do tamanho de referência ou maior: nada muda.
class FitScreen extends StatelessWidget {
  const FitScreen({super.key, required this.child});

  /// Menor área em que as telas do PDV cabem sem apertar.
  static const designSize = Size(1600, 900);

  /// Abaixo disso a letra ficaria pequena demais: a tela rola ou aperta, como antes.
  static const minScale = 0.6;

  /// No Android (tablet pequeno) o arranjo vale mais que o tamanho da letra: reduz até aqui.
  static const androidMinScale = 0.4;

  final Widget child;

  /// Redução para a área [size] (1 = sem redução).
  static double scaleFor(Size size, {double least = minScale}) {
    if (size.isEmpty) return 1;
    final scale = math.min(size.width / designSize.width, size.height / designSize.height);
    return scale >= 1 ? 1 : math.max(scale, least);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      if (!box.hasBoundedWidth || !box.hasBoundedHeight) return child;
      final scale = scaleFor(
        box.biggest,
        least: defaultTargetPlatform == TargetPlatform.android ? androidMinScale : minScale,
      );
      if (scale == 1) return child;
      final media = MediaQuery.of(context);
      final virtual = box.biggest / scale;
      return FittedBox(
        fit: BoxFit.fill,
        alignment: Alignment.topLeft,
        child: SizedBox.fromSize(
          size: virtual,
          child: MediaQuery(
            data: media.copyWith(
              size: virtual,
              padding: media.padding / scale,
              viewPadding: media.viewPadding / scale,
              viewInsets: media.viewInsets / scale,
            ),
            child: child,
          ),
        ),
      );
    },
  );
}
