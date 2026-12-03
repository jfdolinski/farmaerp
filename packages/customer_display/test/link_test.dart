import 'dart:async';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:test/test.dart';

class MemoryLinks implements LinkStore {
  MemoryLinks([this.links = const []]);
  List<DisplayLink> links;
  final saved = <List<DisplayLink>>[];
  @override
  Future<List<DisplayLink>> load() async => links;
  @override
  Future<void> save(List<DisplayLink> next) async => saved.add(links = next);
}

/// PDV de mentira: conhece chaves, pareia e manda a venda.
class FakePdv {
  FakePdv(this.listener, this.keys) {
    listener.listen(_serve);
  }
  static Future<FakePdv> open(Map<String, String> keys, {String host = '127.0.0.1', int port = 0}) async =>
      FakePdv(await ServerSocket.bind(host, port), keys);

  final ServerSocket listener;
  final Map<String, String> keys;
  final live = <SecureChannel>[];
  var tries = 0;
  bool confirm = true;
  bool silent = false;
  DisplayKey? issued;
  int get port => listener.port;

  Future<void> _serve(Socket socket) async {
    tries++;
    try {
      final (channel, id) = await SecureChannel.accept(socket, (id) => keys[id]);
      if ((await channel.receive())?['t'] != 'hello') return channel.close();
      if (id.startsWith('par-')) {
        issued = DisplayKey(id: 'novo', secret: randomToken(32));
        await channel.send({'t': 'paired', ...issued!.toJson()});
        if (confirm) {
          await channel.receive();
          keys['novo'] = issued!.secret;
          await channel.send({'t': 'done'});
          await channel.receive();
        }
        return channel.close();
      }
      live.add(channel);
      if (!silent) await total(channel, 100);
    } catch (_) {
      socket.destroy();
    }
  }

  Future<void> total(SecureChannel channel, int cents) => channel.send({'t': 'state', 'state': DisplayState(phase: DisplayPhase.sale, totalCents: cents).toJson()});

  Future<void> close() async {
    for (final channel in live) {
      channel.close();
    }
    await listener.close();
  }
}

void main() {
  final key = DisplayKey(id: 'tab', secret: randomToken(32));
  final sessions = <DisplaySession>[];
  final pdvs = <FakePdv>[];

  DisplaySession session(LinkStore store, {List<String> neighbors = const [], bool Function(String)? allow, Duration first = const Duration(seconds: 2)}) {
    final made = DisplaySession(
      store: store,
      onChange: () {},
      retryAfter: const Duration(milliseconds: 20),
      retryLimit: const Duration(milliseconds: 50),
      firstMessage: first,
      searchEvery: const Duration(milliseconds: 100),
      allowHost: allow ?? (_) => true,
      neighbors: () async => neighbors,
    );
    sessions.add(made);
    return made;
  }

  Future<FakePdv> pdv(Map<String, String> keys, {String host = '127.0.0.1', int port = 0}) async {
    final made = await FakePdv.open(keys, host: host, port: port);
    pdvs.add(made);
    return made;
  }

  Future<void> until(bool Function() ready) async {
    for (var i = 0; i < 800 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(ready(), isTrue);
  }

  PairingOffer offerOf(FakePdv target, String secret, {List<String> hosts = const ['127.0.0.1']}) =>
      PairingOffer(cashierId: 'c', hosts: hosts, port: target.port, keyId: 'par-1', secret: secret);

  tearDown(() async {
    for (final s in sessions) {
      await s.stop();
    }
    for (final p in pdvs) {
      await p.close();
    }
    sessions.clear();
    pdvs.clear();
  });

  test('recebe a venda, some com ela quando cai e volta sozinho', () async {
    final first = await pdv({'tab': key.secret});
    final tablet = session(MemoryLinks([DisplayLink(hosts: ['127.0.0.1'], port: first.port, key: key)]))..start();
    await until(() => tablet.status == LinkStatus.connected);
    await first.total(first.live.single, 250);
    await until(() => tablet.state?.totalCents == 250);
    await first.close();
    await until(() => tablet.status == LinkStatus.searching);
    expect(tablet.state, isNull);
    await pdv({'tab': key.secret}, port: first.port);
    await until(() => tablet.state?.totalCents == 100);
  });

  test('sem pareamento diz que falta parear; parado não conecta', () async {
    final tablet = session(MemoryLinks())..start();
    await until(() => tablet.status == LinkStatus.unpaired);
    final target = await pdv({'tab': key.secret});
    final other = session(MemoryLinks([DisplayLink(hosts: ['127.0.0.1'], port: target.port, key: key)]))..start();
    await until(() => other.status == LinkStatus.connected);
    await other.stop();
    final tries = target.tries;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect([target.tries, other.state], [tries, null]);
  });

  test('o caixa mudou de endereço: acha na rede, ignora impostor e guarda o novo', () async {
    final impostor = await pdv({'tab': randomToken(32)}, host: '127.0.0.3');
    await pdv({'tab': key.secret}, host: '127.0.0.2', port: impostor.port);
    final store = MemoryLinks([DisplayLink(hosts: ['127.0.0.9'], port: impostor.port, key: key)]);
    final tablet = session(store, neighbors: ['127.0.0.3', '127.0.0.2'])..start();
    await until(() => tablet.status == LinkStatus.connected);
    expect(impostor.tries, greaterThan(0));
    expect(store.saved, hasLength(1));
    expect(store.links.single.hosts, ['127.0.0.2', '127.0.0.9']);
  });

  test('quem aceita e não manda nada é abandonado', () async {
    final mute = await pdv({'tab': key.secret})..silent = true;
    final store = MemoryLinks([DisplayLink(hosts: ['127.0.0.1'], port: mute.port, key: key)]);
    final tablet = session(store, first: const Duration(milliseconds: 100))..start();
    await until(() => mute.tries >= 2);
    expect([tablet.status, store.saved], [LinkStatus.searching, isEmpty]);
  });

  test('pareia, conecta e troca de caixa sem voltar ao antigo', () async {
    final secret = randomToken(32);
    final old = await pdv({'tab': key.secret});
    final target = await pdv({'par-1': secret});
    final store = MemoryLinks([DisplayLink(hosts: ['127.0.0.1'], port: old.port, key: key)]);
    final tablet = session(store)..start();
    await until(() => tablet.status == LinkStatus.connected);
    await tablet.pair(offerOf(target, secret));
    expect(store.links.single.key.id, 'novo');
    await until(() => target.live.length == 1);
  });

  test('confirmação perdida: o caixa anterior continua valendo', () async {
    final secret = randomToken(32);
    final old = await pdv({'tab': key.secret});
    final target = await pdv({'par-1': secret})..confirm = false;
    final store = MemoryLinks([DisplayLink(hosts: ['127.0.0.1'], port: old.port, key: key)]);
    final tablet = session(store)..start();
    await until(() => tablet.status == LinkStatus.connected);
    await expectLater(tablet.pair(offerOf(target, secret)), throwsA(anything));
    expect(store.links.map((link) => link.key.id), ['novo', 'tab']);
    await until(() => tablet.status == LinkStatus.connected);
    await until(() => store.links.length == 1);
    expect(store.links.single.key.id, 'tab');
  });

  test('QR Code com endereço de fora da loja é recusado', () async {
    final secret = randomToken(32);
    final target = await pdv({'par-1': secret});
    final tablet = session(MemoryLinks(), allow: isPrivateHost);
    await expectLater(tablet.pair(offerOf(target, secret, hosts: ['8.8.8.8', 'exemplo.com'])), throwsA(isA<ChannelException>()));
    expect(target.tries, 0);
    expect(['10.1.1.1', '172.16.0.1', '172.32.0.1', '192.168.0.9', '192.169.0.1', '::1'].map(isPrivateHost), [true, true, false, true, false, false]);
  });

  test('caixa guardado volta igual', () {
    final link = DisplayLink(hosts: ['10.0.0.1'], port: 1, key: key);
    expect(DisplayLink.fromJson(link.toJson()).toJson(), link.toJson());
    expect(link.at('10.0.0.2').hosts, ['10.0.0.2', '10.0.0.1']);
  });
}
