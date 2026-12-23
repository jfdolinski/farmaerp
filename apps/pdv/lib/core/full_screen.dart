import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// PDV na tela inteira do Android, sem a barra de status e sem os botões do sistema (arrastar da borda
/// mostra os dois por um instante). O teclado e a troca de aplicativo trazem as barras de volta, e
/// aqui elas são escondidas de novo.
class FullScreen with WidgetsBindingObserver {
  double _keyboard = 0;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    _hide();
  }

  void stop() => WidgetsBinding.instance.removeObserver(this);

  void _hide() => unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _hide();
  }

  @override
  void didChangeMetrics() {
    final keyboard = WidgetsBinding.instance.platformDispatcher.views.first.viewInsets.bottom;
    if (_keyboard > 0 && keyboard == 0) _hide();
    _keyboard = keyboard;
  }
}
