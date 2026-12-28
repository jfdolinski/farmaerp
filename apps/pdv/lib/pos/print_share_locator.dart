import 'package:print_share/print_share.dart';

import '../core/secret_store.dart';
import '../local/local_database.dart';
import 'shared_printer.dart';

/// Procura na rede o computador pareado e devolve o endereço dele. Trocável nos testes.
typedef PrintServerSearch = Future<String?> Function(PrintShareSettings settings, Future<bool> Function(String host) proves);

Future<String?> searchPrintServer(PrintShareSettings settings, Future<bool> Function(String host) proves) async {
  final found = await sweepPrintServers(
    await printServerCandidates(near: settings.host),
    settings.port,
    (host) async => await proves(host) ? host : null,
    first: true,
  );
  return found.firstOrNull;
}

/// Conversa com o Suri Impressão pareado e o reencontra quando o endereço muda. Há um só no PDV: a
/// pausa depois de uma busca sem resultado vale para todas as impressões.
class PrintShareLocator {
  PrintShareLocator({
    required this.database,
    required this.secrets,
    this.connect = defaultPrintShareConnect,
    this.search = searchPrintServer,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final LocalDatabase database;
  final SecretStore secrets;
  final PrintShareConnect connect;
  final PrintServerSearch search;
  final DateTime Function() _clock;

  /// Computador desligado: a próxima venda não espera outra busca logo em seguida.
  static const _pause = Duration(minutes: 5);

  Future<bool>? _searching;
  DateTime? _nextSearch;
  String? _keyId;

  /// Faz [action] no servidor pareado. Se nem conectou, ou se quem atende não reconhece este PDV,
  /// procura o computador e tenta mais uma vez. Se o pedido pode ter chegado, não repete. Com [force]
  /// (alguém pediu na tela), procura mesmo dentro da pausa.
  Future<T> run<T>(Future<T> Function(PrintShareClient client) action, {bool force = false}) async {
    try {
      return await action(await _client());
    } on PrintShareException catch (error) {
      final elsewhere = (error.error == PrintShareError.offline && !error.sent) || error.error == PrintShareError.unauthorized;
      if (!elsewhere || !await _relocate(force)) rethrow;
      return action(await _client());
    }
  }

  /// Conferência de tempos em tempos, para o endereço já estar certo antes da próxima venda.
  Future<void> check() async {
    if (PrintShareSettings.read(database) == null) return;
    try {
      await run((client) => client.printers());
    } on PrintShareException {
      // Desligado ou fora da rede: a próxima conferência procura de novo.
    }
  }

  Future<PrintShareClient> _client() async {
    final settings = PrintShareSettings.read(database);
    final secret = settings == null ? null : await secrets.read(printShareSecretKey);
    if (settings == null || secret == null) throw const PrintShareException(PrintShareError.unauthorized);
    return connect(settings.host, settings.port, PrintKey(id: settings.keyId, secret: secret));
  }

  Future<bool> _relocate(bool force) => _searching ??= _find(force).whenComplete(() => _searching = null);

  Future<bool> _find(bool force) async {
    final settings = PrintShareSettings.read(database);
    final secret = await secrets.read(printShareSecretKey);
    if (settings == null || secret == null) return false;
    final next = _nextSearch;
    if (!force && _keyId == settings.keyId && next != null && _clock().isBefore(next)) return false;
    _keyId = settings.keyId;
    String? host;
    try {
      host = await search(
        settings,
        (host) => connect(host, settings.port, PrintKey(id: settings.keyId, secret: secret)).proves(),
      );
    } catch (_) {
      // Sem rede neste computador.
    }
    _nextSearch = host == null || host == settings.host ? _clock().add(_pause) : null;
    if (host == null || host == settings.host) return false;
    // Lê de novo: durante a busca alguém pode ter despareado, pareado outro ou trocado a impressora.
    final now = PrintShareSettings.read(database);
    if (now == null || now.keyId != settings.keyId) return false;
    now.at(host).write(database);
    return true;
  }
}
