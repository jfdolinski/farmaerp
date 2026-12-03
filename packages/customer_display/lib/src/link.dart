import 'dart:async';
import 'dart:io';

import 'channel.dart';
import 'client.dart';
import 'pairing.dart';
import 'state.dart';

/// Faixas de rede privada (a rede da loja).
bool isPrivateHost(String host) {
  final raw = InternetAddress.tryParse(host)?.rawAddress;
  if (raw == null || raw.length != 4) return false;
  return raw[0] == 10 || (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31) || (raw[0] == 192 && raw[1] == 168);
}

/// Caixa conhecido pelo tablet: a chave identifica; o endereço é só onde ele foi visto.
class DisplayLink {
  const DisplayLink({required this.hosts, required this.port, required this.key});

  factory DisplayLink.fromJson(Map<String, dynamic> json) => DisplayLink(
    hosts: (json['hosts'] as List).cast<String>(),
    port: json['port'] as int,
    key: DisplayKey.fromJson(json['key'] as Map<String, dynamic>),
  );

  final List<String> hosts;
  final int port;
  final DisplayKey key;

  /// O mesmo caixa, com [host] em primeiro.
  DisplayLink at(String host) =>
      DisplayLink(hosts: [host, ...hosts.where((other) => other != host)].take(4).toList(), port: port, key: key);

  Map<String, Object?> toJson() => {'hosts': hosts, 'port': port, 'key': key.toJson()};
}

/// Onde o tablet guarda os caixas: o mais novo primeiro.
abstract interface class LinkStore {
  Future<List<DisplayLink>> load();
  Future<void> save(List<DisplayLink> links);
}

enum LinkStatus { unpaired, searching, connected }

/// Mantém o tablet ligado ao caixa: reconecta sozinho e, se o caixa mudou de endereço, procura na rede.
class DisplaySession {
  DisplaySession({
    required this.store,
    required this.onChange,
    this.name = 'Tablet',
    this.retryAfter = const Duration(seconds: 2),
    this.retryLimit = const Duration(seconds: 15),
    this.firstMessage = const Duration(seconds: 10),
    this.probe = const Duration(milliseconds: 800),
    this.searchEvery = const Duration(minutes: 1),
    this.allowHost = isPrivateHost,
    Future<List<String>> Function()? neighbors,
  }) : _neighbors = neighbors ?? localNeighbors;

  static const _roundsBeforeSearch = 3;
  static const _batch = 32;

  final LinkStore store;
  final void Function() onChange;
  final String name;
  final Duration retryAfter;
  final Duration retryLimit;
  final Duration firstMessage;
  final Duration probe;
  final Duration searchEvery;
  final bool Function(String host) allowHost;
  final Future<List<String>> Function() _neighbors;

  LinkStatus status = LinkStatus.searching;

  /// Venda do caixa. Null sem conexão: a última venda nunca fica parada na tela.
  DisplayState? state;

  /// Resposta do PDV ao cliente (saldos, PIN gravado ou recusa).
  void Function(Map<String, dynamic> message)? onReply;

  DisplayClient? _client;

  /// Manda ao PDV o que o cliente digitou. Sem conexão, falha.
  Future<void> send(Map<String, Object?> message) async {
    final client = _client;
    if (client == null || state == null) throw const ChannelException('sem conexão');
    await client.send(message).timeout(const Duration(seconds: 5));
  }

  Completer<void>? _waking;
  var _run = 0;
  Future<void> _loop = Future.value();

  bool get running => _run.isOdd;

  void start() {
    if (running) return;
    final run = ++_run;
    _loop = _loop.then((_) => _keep(run));
  }

  /// Para de atender (app em segundo plano ou fechado).
  Future<void> stop() async {
    if (running) _run++;
    _client?.close();
    _wake();
    await _loop;
  }

  /// Usa o QR Code. A chave anterior continua guardada até a nova conectar, para uma confirmação
  /// perdida no caminho não deixar o tablet sem caixa.
  Future<void> pair(PairingOffer offer) async {
    final hosts = offer.hosts.where(allowHost).toList();
    if (hosts.isEmpty) throw const ChannelException('endereço fora da rede da loja');
    final resume = running;
    await stop();
    try {
      final old = await store.load();
      DisplayLink? fresh;
      final usable = PairingOffer(cashierId: offer.cashierId, hosts: hosts, port: offer.port, keyId: offer.keyId, secret: offer.secret);
      await DisplayClient.pair(
        usable,
        name: name,
        store: (key) => store.save([fresh = DisplayLink(hosts: hosts, port: offer.port, key: key), ...old.take(1)]),
      );
      // Confirmado: o caixa anterior sai, senão uma falha de rede faria o tablet voltar para ele.
      await store.save([fresh!]);
    } finally {
      if (resume) start();
    }
  }

  Future<void> _keep(int run) async {
    var failures = 0;
    DateTime? searched;
    _set(LinkStatus.searching);
    while (run == _run) {
      var served = false;
      try {
        final links = await store.load();
        if (run != _run) return;
        if (links.isEmpty) {
          _set(LinkStatus.unpaired);
          await _sleep(retryLimit, run);
          continue;
        }
        served = await _tryKnown(links, run);
        if (!served && run == _run && failures + 1 >= _roundsBeforeSearch) {
          final now = DateTime.now();
          if (searched == null || now.difference(searched) >= searchEvery) {
            searched = now;
            served = await _search(links, run);
          }
        }
      } catch (_) {
        // Armazenamento ou rede falhou: tenta de novo.
      }
      failures = served ? 0 : failures + 1;
      if (run != _run) return;
      final wait = retryAfter * (failures < 1 ? 1 : failures);
      await _sleep(wait < retryLimit ? wait : retryLimit, run);
    }
  }

  Future<bool> _tryKnown(List<DisplayLink> links, int run) async {
    for (final link in links) {
      for (final host in link.hosts) {
        if (run != _run) return false;
        if (await _serve(link, host, run)) return true;
      }
    }
    return false;
  }

  /// Procura o caixa na faixa da rede do tablet. Quem não tem a chave não passa por caixa.
  Future<bool> _search(List<DisplayLink> links, int run) async {
    final known = {for (final link in links) ...link.hosts};
    final hosts = [...(await _neighbors()).where((host) => !known.contains(host))];
    for (final port in {for (final link in links) link.port}) {
      for (var i = 0; i < hosts.length; i += _batch) {
        if (run != _run) return false;
        final found = await Future.wait([
          for (final host in hosts.skip(i).take(_batch)) _answers(host, port).then((yes) => yes ? host : null),
        ]);
        for (final host in found.nonNulls) {
          for (final link in links.where((link) => link.port == port)) {
            if (run != _run) return false;
            if (await _serve(link, host, run)) return true;
          }
        }
      }
    }
    return false;
  }

  Future<bool> _answers(String host, int port) async {
    try {
      (await Socket.connect(host, port, timeout: probe)).destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Fica ligado até cair. Devolve se chegou a receber a venda: só a primeira mensagem decifrada prova
  /// que é o caixa, e só então o endereço é guardado.
  Future<bool> _serve(DisplayLink link, String host, int run) async {
    var served = false;
    DisplayClient? client;
    Timer? limit;
    try {
      client = _client = await DisplayClient.connect(host, link.port, link.key, name: name);
      if (run != _run) return false;
      limit = Timer(firstMessage, client.close);
      await for (final next in client.states(onReply: (message) {
        if (run == _run) onReply?.call(message);
      })) {
        if (run != _run) break;
        if (!served) {
          served = true;
          limit.cancel();
          state = next;
          _set(LinkStatus.connected);
          // Só a chave que funcionou fica. Se não der para gravar, a tela segue.
          try {
            await store.save([link.at(host)]);
          } catch (_) {}
        } else {
          state = next;
          onChange();
        }
      }
    } catch (_) {
      // Caiu ou não era o caixa: quem chamou decide o próximo passo.
    } finally {
      limit?.cancel();
      client?.close();
      _client = null;
      state = null;
      if (served) _set(LinkStatus.searching);
    }
    return served;
  }

  void _set(LinkStatus next) {
    status = next;
    onChange();
  }

  Future<void> _sleep(Duration time, int run) async {
    if (run != _run) return;
    final waking = _waking = Completer<void>();
    final timer = Timer(time, _wake);
    await waking.future;
    timer.cancel();
  }

  void _wake() {
    final waking = _waking;
    _waking = null;
    if (waking != null && !waking.isCompleted) waking.complete();
  }
}

/// Endereços da mesma faixa (/24) das redes privadas deste aparelho.
Future<List<String>> localNeighbors() async {
  final own = <String>{};
  for (final interface in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
    for (final address in interface.addresses) {
      if (isPrivateHost(address.address)) own.add(address.address);
    }
  }
  return [
    for (final prefix in {for (final host in own) host.substring(0, host.lastIndexOf('.'))})
      for (var last = 1; last < 255; last++)
        if (!own.contains('$prefix.$last')) '$prefix.$last',
  ];
}
