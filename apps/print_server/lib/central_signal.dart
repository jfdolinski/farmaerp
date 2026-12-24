import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'share_state.dart';

/// Avisa a central, a cada minuto, que este computador está ligado: é o que mostra o Suri Impressão
/// online em Terminais, mesmo com os caixas fechados. Só começa depois que um caixa pareado o apresenta.
/// Falha de internet só espera a próxima vez, e nada aqui atrapalha a impressão.
class CentralSignal {
  CentralSignal({
    required this.apiUrl,
    required this.state,
    this.client = HttpClient.new,
    @visibleForTesting this.allowHttp = false,
  }) {
    state.onIntroduced = () => _skip = 0;
  }

  final String apiUrl;
  final ShareState state;
  final HttpClient Function() client;

  /// Só nos testes, com o servidor na própria máquina.
  final bool allowHttp;

  /// Minutos sem insistir quando a central não conhece este computador.
  static const _unknownWait = 10;
  static const _timeout = Duration(seconds: 20);

  Timer? _timer;
  bool _sending = false;
  int _skip = 0;

  void start() {
    unawaited(tick());
    _timer = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(tick()));
  }

  void stop() => _timer?.cancel();

  Future<void> tick() async {
    final base = Uri.tryParse(apiUrl);
    // Só endereço protegido: a chave não passa aberta pela rede.
    if (_sending || !state.introduced || base == null || (base.scheme != 'https' && !allowHttp)) return;
    if (_skip > 0) {
      _skip -= 1;
      return;
    }
    _sending = true;
    final http = client()..connectionTimeout = _timeout;
    try {
      final request = await http.postUrl(Uri.parse('${apiUrl.replaceFirst(RegExp(r'/+$'), '')}/suri-impressao/sinal')).timeout(_timeout);
      request.followRedirects = false;
      request.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.authorizationHeader, 'Bearer ${state.centralToken}');
      request.write(jsonEncode({'appVersion': state.version, 'printers': sharedNames(state)}));
      final response = await request.close().timeout(_timeout);
      await response.drain<void>().timeout(_timeout);
      if (response.statusCode == HttpStatus.unauthorized) _skip = _unknownWait;
    } catch (_) {
      // Sem internet: fica para o próximo minuto.
    } finally {
      http.close(force: true);
      _sending = false;
    }
  }

  /// Nomes no limite que a central aceita.
  static List<String> sharedNames(ShareState state) => [
    for (final printer in state.printers.take(50)) printer.name.length > 100 ? printer.name.substring(0, 100) : printer.name,
  ];
}
