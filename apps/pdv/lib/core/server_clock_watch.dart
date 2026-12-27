import '../local/local_database.dart';
import 'local_logger.dart';
import 'server_clock.dart';

/// Guarda no caixa a última hora conferida com o servidor (para a próxima abertura sem internet) e põe
/// no log a diferença do relógio do aparelho, uma vez a cada mudança.
void watchServerClock(ServerClock clock, LocalDatabase database, LocalLogger? logger) {
  const key = 'server_time';
  final saved = DateTime.tryParse(database.setting(key) ?? '');
  clock.remember([saved, database.lastSaleAt]);
  if (clock.behindHistory) logger?.warn('Relógio do aparelho atrasado na abertura', fields: {'error_code': 'FA442'});
  DateTime? kept;
  int? told;
  clock.onChecked = (server) {
    if (kept == null || server.difference(kept!).abs() >= const Duration(minutes: 1)) {
      kept = server;
      database.setSetting(key, server.toUtc().toIso8601String());
    }
    final minutes = clock.wrong ? (clock.drift.inSeconds / 60).round() : null;
    if (minutes == null) {
      told = null;
    } else if (told == null || (told! - minutes).abs() > 1) {
      told = minutes;
      logger?.warn('Relógio do aparelho diferente do servidor', fields: {'error_code': 'FA441', 'drift_minutes': minutes});
    }
  };
}
