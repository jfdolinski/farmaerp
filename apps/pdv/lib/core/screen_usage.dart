import 'dart:async';

import 'package:customer_display/customer_display.dart' show DisplayPhase;
import 'package:flutter/widgets.dart';

import '../local/local_database.dart';
import '../pos/pos_controller.dart';
import 'local_logger.dart';
import 'server_clock.dart';

/// Uso do sistema (Plataforma): conta as telas e janelas abertas neste terminal, com ou sem internet.
///
/// Vai só o código fixo da tela, a quantidade e quem usou (para contar pessoas): nunca o título, o
/// cliente, o produto, o valor ou o que foi pesquisado. A contagem espera no banco local e sobe
/// resumida pela outbox. Falha aqui nunca chega ao operador.
class ScreenUsage extends NavigatorObserver {
  ScreenUsage({required this.database, required this.pos, this.logger, DateTime Function()? clock}) : _clock = clock ?? pdvNow {
    pos.addListener(_onPos);
    _onPos();
  }

  final LocalDatabase database;
  final PosController pos;
  final LocalLogger? logger;
  final DateTime Function() _clock;

  Timer? _timer;
  String? _base;
  String? _baseDay;
  bool _paying = false;
  DisplayPhase? _phase;
  bool _failed = false;

  /// Confere de tempos em tempos se há contagem para subir.
  void start() {
    _flush();
    _timer ??= Timer.periodic(const Duration(minutes: 5), (_) {
      _onPos();
      _flush();
    });
  }

  void dispose() {
    _timer?.cancel();
    pos.removeListener(_onPos);
  }

  /// Toda janela com nome (routeSettings) conta quando abre; as perguntas de sim ou não ficam sem nome.
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final name = route.settings.name;
    if (name != null && !name.startsWith('/')) _count('pdv', name);
  }

  /// Tela do cliente: cada etapa mostrada no tablet.
  void displayed(DisplayPhase phase) {
    if (phase == _phase) return;
    _phase = phase;
    _count('display', switch (phase) {
      DisplayPhase.idle => 'espera',
      DisplayPhase.sale => 'venda',
      DisplayPhase.paying => 'pagamento',
      DisplayPhase.done => 'concluida',
    });
  }

  String get _screen {
    if (pos.quoteMode) return 'orcamento';
    if (pos.operator == null) return 'entrada';
    if (pos.session == null) return 'abertura-caixa';
    return pos.screen == 'self_service' ? 'autoatendimento' : 'caixa';
  }

  /// A tela de fundo conta quando muda, e uma vez por dia quando o PDV fica aberto de um dia para o outro.
  void _onPos() {
    try {
      final now = _clock();
      final day = '${now.year}-${now.month}-${now.day}';
      final screen = _screen;
      if (screen != _base || day != _baseDay) {
        _base = screen;
        _baseDay = day;
        _count('pdv', screen);
      }
      if (pos.paying && !_paying) _count('pdv', 'pagamento');
      _paying = pos.paying;
    } catch (error) {
      _warn(error);
    }
  }

  void _count(String app, String screen) {
    try {
      // Quem vê a tela do cliente é o cliente: não conta como pessoa da equipe.
      database.countScreen(app: app, screen: screen, userId: app == 'display' ? null : pos.actor?.id, now: _clock());
    } catch (error) {
      _warn(error);
    }
  }

  void _flush() {
    try {
      database.enqueueScreenUsage(now: _clock());
    } catch (error) {
      _warn(error);
    }
  }

  /// Um aviso só por abertura do PDV: a contagem não pode encher o log.
  void _warn(Object error) {
    if (_failed) return;
    _failed = true;
    logger?.warn('O uso das telas não foi contado', fields: {'err': error.toString()});
  }
}
