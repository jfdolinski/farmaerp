import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'client.dart';
import 'protocol.dart';

/// Computador com o Suri Impressão achado na rede da loja. O nome é só para mostrar: quem prova que
/// é o computador pareado é [PrintShareClient.proves].
class FoundPrintServer {
  const FoundPrintServer({required this.host, required this.port, required this.name});

  final String host;
  final int port;
  final String name;
}

/// Faixas de rede privada (a rede da loja).
bool _isPrivate(InternetAddress address) {
  final raw = address.rawAddress;
  return raw.length == 4 &&
      (raw[0] == 10 || (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31) || (raw[0] == 192 && raw[1] == 168));
}

/// Endereços onde o Suri Impressão pode estar: este computador e os vizinhos da mesma faixa (/24),
/// começando pela faixa de [near], o último endereço conhecido.
Future<List<String>> printServerCandidates({String? near}) async {
  final own = <String>[
    for (final interface in await NetworkInterface.list(type: InternetAddressType.IPv4))
      for (final address in interface.addresses)
        if (_isPrivate(address)) address.address,
  ];
  String prefixOf(String host) => host.contains('.') ? host.substring(0, host.lastIndexOf('.')) : host;
  final prefixes = {for (final host in own) prefixOf(host)}.toList();
  if (near != null && prefixes.remove(prefixOf(near))) prefixes.insert(0, prefixOf(near));
  return {
    ...own,
    for (final prefix in prefixes)
      for (var last = 1; last < 255; last++) '$prefix.$last',
  }.toList();
}

/// Procura quem atende na porta do Suri Impressão e passa por [check] (nulo: não serve). Com [first],
/// para no primeiro que servir. A busca toda termina em [limit]: ela roda no meio da impressão.
Future<List<T>> sweepPrintServers<T extends Object>(
  List<String> hosts,
  int port,
  Future<T?> Function(String host) check, {
  bool first = false,
  Duration limit = const Duration(seconds: 6),
}) async {
  const parallel = 128;
  const knock = Duration(milliseconds: 700);
  final found = <String, T>{};
  final done = Completer<void>();
  var next = 0;

  Future<void> worker() async {
    while (next < hosts.length && !done.isCompleted) {
      final host = hosts[next++];
      try {
        final socket = await Socket.connect(host, port, timeout: knock);
        socket.destroy();
        final result = await check(host).timeout(const Duration(seconds: 3));
        if (result == null || done.isCompleted) continue;
        found[host] = result;
        if (first) done.complete();
      } catch (_) {
        // Ninguém nesse endereço, ou não é o Suri Impressão.
      }
    }
  }

  final timer = Timer(limit, () {
    if (!done.isCompleted) done.complete();
  });
  unawaited(Future.wait([for (var i = 0; i < min(parallel, hosts.length); i++) worker()]).then((_) {
    if (!done.isCompleted) done.complete();
  }));
  await done.future;
  timer.cancel();
  return [for (final host in hosts) ?found[host]];
}

/// Computadores com o Suri Impressão na rede, para escolher no pareamento.
Future<List<FoundPrintServer>> findPrintServers({int port = printSharePort, List<String>? hosts}) async {
  final candidates = hosts ?? await printServerCandidates();
  final found = await sweepPrintServers(candidates, port, (host) async {
    final info = await PrintShareClient(host: host, port: port).info();
    return FoundPrintServer(host: host, port: port, name: info.name);
  });
  // Este computador pode ter mais de um endereço: aparece uma vez só.
  final own = {
    for (final interface in await NetworkInterface.list(type: InternetAddressType.IPv4))
      for (final address in interface.addresses) address.address,
  };
  var here = false;
  return [
    for (final server in found)
      if (!own.contains(server.host) || !here) () {
        if (own.contains(server.host)) here = true;
        return server;
      }(),
  ];
}
