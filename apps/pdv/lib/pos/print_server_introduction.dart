import 'package:print_share/print_share.dart';

import '../local/local_database.dart';
import 'print_share_locator.dart';
import 'shared_printer.dart';

/// Apresenta à central o Suri Impressão com que este caixa está pareado, para ele aparecer em Terminais.
/// Roda depois da sincronização, de meia em meia hora ou logo que o pareamento muda. Falha tenta de
/// novo em cinco minutos: imprimir não depende disso.
class PrintServerIntroduction {
  PrintServerIntroduction({
    required this.database,
    required this.locator,
    required this.send,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final LocalDatabase database;
  final PrintShareLocator locator;

  /// Manda à central (com o token do terminal).
  final Future<void> Function(PrintServerIdentity identity) send;
  final DateTime Function() _clock;

  static const _interval = Duration(minutes: 30);
  static const _retry = Duration(minutes: 5);

  String? _keyId;
  DateTime? _next;

  Future<void> tick() async {
    final settings = PrintShareSettings.read(database);
    if (settings == null) return;
    final now = _clock();
    final next = _next;
    if (_keyId == settings.keyId && next != null && now.isBefore(next)) return;
    _keyId = settings.keyId;
    _next = now.add(_retry);
    final identity = await locator.run((client) => client.identity());
    if (identity != null) await send(identity);
    _next = now.add(_interval);
  }
}
