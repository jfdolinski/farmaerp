import 'package:flutter/material.dart';

/// Rolagem igual em todo aparelho: a do Windows, com a barra visível e sem o efeito de esticar do
/// Android. Arrastar com o dedo continua funcionando.
class PdvScrollBehavior extends MaterialScrollBehavior {
  const PdvScrollBehavior();

  @override
  TargetPlatform getPlatform(BuildContext context) => TargetPlatform.windows;
}
