import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/foundation.dart';

import '../core/local_logger.dart';
import '../core/secret_store.dart';
import '../local/local_database.dart';
import '../pos/pos_auth.dart';
import '../pos/pos_controller.dart';
import 'sale_state.dart';

/// Tela do cliente: atende um tablet na rede da loja. Desligada, não abre porta nenhuma.
class DisplayServer extends ChangeNotifier {
  DisplayServer({
    required this.controller,
    required this.database,
    required this.store,
    this.logger,
    this.downloadUrl,
    this.port = displayPort,
    this.doneFor = const Duration(seconds: 15),
    this.offerFor = const Duration(minutes: 5),
    this.heartbeat = const Duration(seconds: 10),
    this.handshakeLimit = const Duration(seconds: 5),
    InternetAddress? address,
    Future<List<String>> Function()? hosts,
    DateTime Function()? clock,
  }) : _address = address ?? InternetAddress.anyIPv4,
       _hosts = hosts ?? _localHosts,
       _clock = clock ?? DateTime.now;

  static const enabledKey = 'customer_display_enabled';
  static const _keyName = 'customer_display_key';
  static const _cashierName = 'customer_display_cashier';
  static const _maxConnections = 4;

  final PosController controller;
  final LocalDatabase database;
  final SecretStore store;
  final LocalLogger? logger;

  /// Endereço do app do tablet, para o QR Code de baixar (null: sem esse passo).
  final String? downloadUrl;
  final int port;
  final Duration doneFor;
  final Duration offerFor;
  final Duration heartbeat;
  final Duration handshakeLimit;
  final InternetAddress _address;
  final Future<List<String>> Function() _hosts;
  final DateTime Function() _clock;

  ServerSocket? _listener;
  DisplayKey? _key;
  PairingOffer? _offer;
  DateTime? _offerUntil;
  SecureChannel? _tablet;
  final _open = <Socket>{};
  final _channels = <SecureChannel>{};
  Timer? _beat;
  Timer? _doneTimer;
  CompletedSale? _seen;
  CompletedSale? _done;
  String? _lastSent;
  bool _pushing = false;
  bool _again = false;
  bool _disposed = false;

  bool get enabled => _listener != null;
  bool get paired => _key != null;
  bool get connected => _tablet != null;
  int? get boundPort => _listener?.port;

  /// QR Code à espera do tablet (null depois de usado ou vencido).
  PairingOffer? get offer => _offerValid ? _offer : null;
  bool get _offerValid => _offer != null && _clock().isBefore(_offerUntil!);

  /// Ao abrir o PDV: volta a atender se estava ligada. Nunca atrapalha a abertura do caixa.
  Future<void> start() async {
    try {
      final saved = await store.read(_keyName);
      if (saved != null) _key = DisplayKey.fromJson(jsonDecode(saved) as Map<String, dynamic>);
      if (database.setting(enabledKey) == 'true') await _listen();
    } catch (error) {
      logger?.warn('Tela do cliente não iniciou', fields: {'error_code': 'FA600', 'err': '$error'});
    }
    _changed();
  }

  /// Liga e grava a escolha. Sem conseguir abrir a porta, avisa com FA600.
  Future<void> enable() async {
    try {
      await _listen();
    } on SocketException catch (error) {
      logger?.warn('Tela do cliente não abriu a porta', fields: {'error_code': 'FA600', 'err': '$error'});
      throw const PosException('FA600');
    }
    database.setSetting(enabledKey, 'true');
    logger?.info('Tela do cliente ligada', fields: {'user_code': controller.actor?.code});
    _changed();
  }

  Future<void> disable() async {
    database.setSetting(enabledKey, null);
    await _stop();
    logger?.info('Tela do cliente desligada', fields: {'user_code': controller.actor?.code});
    _changed();
  }

  /// Esquece o tablet: ele para de receber na hora e só volta com um QR Code novo.
  Future<void> forget() async {
    await store.delete(_keyName);
    _key = null;
    _dropTablet();
    logger?.info('Tela do cliente esquecida', fields: {'user_code': controller.actor?.code});
    _changed();
  }

  /// QR Code novo (o anterior deixa de valer). O tablet atual continua até o novo confirmar.
  Future<PairingOffer> createOffer() async {
    if (!enabled) await enable();
    final hosts = await _hosts();
    if (hosts.isEmpty) throw const PosException('FA600');
    var cashier = await store.read(_cashierName);
    if (cashier == null) await store.write(_cashierName, cashier = randomToken(16));
    _offer = PairingOffer(cashierId: cashier, hosts: hosts, port: boundPort!, keyId: 'par-${randomToken(9)}', secret: randomToken(32));
    _offerUntil = _clock().add(offerFor);
    _changed();
    return _offer!;
  }

  void cancelOffer() {
    _offer = null;
    _changed();
  }

  Future<void> _listen() async {
    if (_listener != null) return;
    final listener = await ServerSocket.bind(_address, port);
    _listener = listener;
    _seen = controller.lastSale;
    listener.listen(_accept, onError: (Object error) => logger?.warn('Tela do cliente: falha na rede', fields: {'err': '$error'}));
    controller.addListener(_onSale);
    _beat = Timer.periodic(heartbeat, (_) => _ping());
  }

  Future<void> _stop() async {
    controller.removeListener(_onSale);
    _beat?.cancel();
    _doneTimer?.cancel();
    _done = null;
    _offer = null;
    final listener = _listener;
    _listener = null;
    for (final channel in [..._channels]) {
      channel.close();
    }
    for (final socket in [..._open]) {
      socket.destroy();
    }
    _tablet = null;
    await listener?.close();
  }

  Future<void> _accept(Socket socket) async {
    // Só a rede da loja, e poucas conexões por vez.
    if (!isLocalAddress(socket.remoteAddress) || _open.length >= _maxConnections) return socket.destroy();
    _open.add(socket);
    SecureChannel? channel;
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final (accepted, keyId) = await SecureChannel.accept(socket, _secretOf).timeout(handshakeLimit);
      channel = accepted;
      _channels.add(channel);
      // Só quem tem o segredo consegue mandar a primeira mensagem.
      final hello = await channel.receive().timeout(handshakeLimit);
      if (!enabled || hello?['t'] != 'hello') return;
      if (keyId == _key?.id) {
        await _serve(channel);
      } else {
        await _pair(channel, keyId);
      }
    } catch (error) {
      logger?.debug('Tela do cliente: conexão recusada', fields: {'err': '$error'});
    } finally {
      channel?.close();
      _channels.remove(channel);
      socket.destroy();
      _open.remove(socket);
      if (channel != null && identical(_tablet, channel)) {
        _tablet = null;
        _changed();
      }
    }
  }

  String? _secretOf(String keyId) {
    if (keyId == _key?.id) return _key!.secret;
    if (_offerValid && keyId == _offer!.keyId) return _offer!.secret;
    return null;
  }

  Future<void> _pair(SecureChannel channel, String keyId) async {
    if (!_offerValid || _offer!.keyId != keyId) return;
    // Uso único: gasto assim que um tablet se apresenta com ele.
    _offer = null;
    _changed();
    final key = DisplayKey(id: randomToken(12), secret: randomToken(32));
    await channel.send({'t': 'paired', ...key.toJson()});
    final stored = await channel.receive().timeout(handshakeLimit);
    if (!enabled || stored?['t'] != 'stored') return;
    // O tablet anterior só sai depois de o novo guardar a chave.
    await store.write(_keyName, jsonEncode(key.toJson()));
    _key = key;
    _dropTablet();
    logger?.info('Tela do cliente pareada');
    _changed();
    await channel.send({'t': 'done'});
    // Espera o tablet fechar para a confirmação não se perder.
    await channel.receive().timeout(handshakeLimit, onTimeout: () => null);
  }

  Future<void> _serve(SecureChannel channel) async {
    _dropTablet();
    _tablet = channel;
    _lastSent = null;
    _changed();
    _push();
    // Nesta versão o tablet só assiste: o que ele mandar é ignorado.
    while (await channel.receive() != null) {}
  }

  void _dropTablet() {
    final old = _tablet;
    _tablet = null;
    old?.close();
  }

  void _onSale() {
    final last = controller.lastSale;
    if (!identical(last, _seen)) {
      _seen = last;
      if (last != null) {
        _done = last;
        _doneTimer?.cancel();
        _doneTimer = Timer(doneFor, () {
          _done = null;
          _push();
        });
      }
    }
    // Começou outra venda ou alguém saiu do caixa: o agradecimento acaba.
    if (!controller.cart.isEmpty || (!controller.quoteMode && controller.operator == null)) _done = null;
    _push();
  }

  /// Manda o estado atual. Várias mudanças seguidas viram um envio só, sempre com o mais novo.
  Future<void> _push() async {
    if (_pushing) {
      _again = true;
      return;
    }
    _pushing = true;
    try {
      do {
        _again = false;
        final tablet = _tablet;
        if (tablet == null) break;
        final state = displayStateOf(controller, done: _done).toJson();
        final text = jsonEncode(state);
        if (text == _lastSent) break;
        _lastSent = text;
        await _send(tablet, {'t': 'state', 'state': state});
      } while (_again);
    } finally {
      _pushing = false;
    }
  }

  void _ping() {
    if (_offer != null && !_offerValid) cancelOffer();
    final tablet = _tablet;
    if (tablet != null) unawaited(_send(tablet, {'t': 'ping'}));
  }

  /// Tablet que não lê há muito tempo é desligado: ele reconecta sozinho.
  Future<void> _send(SecureChannel channel, Map<String, Object?> message) async {
    try {
      await channel.send(message).timeout(const Duration(seconds: 15));
    } catch (_) {
      channel.close();
    }
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_stop());
    super.dispose();
  }

  static Future<List<String>> _localHosts() async => [
    for (final interface in await NetworkInterface.list(type: InternetAddressType.IPv4))
      for (final address in interface.addresses)
        if (!address.isLoopback && isLocalAddress(address)) address.address,
  ].take(4).toList();
}

/// Endereço da própria loja (faixas privadas) ou desta máquina.
bool isLocalAddress(InternetAddress address) {
  if (address.isLoopback) return true;
  final raw = address.rawAddress;
  if (raw.length != 4) return false;
  return raw[0] == 10 || (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31) || (raw[0] == 192 && raw[1] == 168);
}
