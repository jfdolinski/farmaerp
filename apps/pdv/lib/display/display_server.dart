import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/foundation.dart';

import '../core/document.dart';
import '../core/error_display.dart';
import '../core/local_logger.dart';
import '../core/secret_store.dart';
import '../core/server_clock.dart';
import '../local/local_database.dart';
import '../pos/receipt.dart' show formatInvoiceDocument;
import '../pos/pos_auth.dart';
import '../pos/pos_controller.dart';
import '../terminal/terminal_api.dart';
import 'sale_state.dart';

/// PIN e saldos do cliente na central (só com internet).
abstract interface class CustomerPinApi {
  Future<void> savePin({required String operatorId, required String customerId, required String pin});
  Future<Map<String, dynamic>> balances({required String customerId, required String pin});
}

/// Tela do cliente: atende um tablet na rede da loja. Desligada, não abre porta nenhuma.
class DisplayServer extends ChangeNotifier {
  DisplayServer({
    required this.controller,
    required this.database,
    required this.store,
    this.logger,
    this.downloadUrl,
    this.pinApi,
    this.askFor = const Duration(minutes: 2),
    this.answerFor = const Duration(seconds: 8),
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
       _clock = clock ?? pdvNow;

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

  /// Etapa mostrada no tablet, para o uso do sistema.
  void Function(DisplayPhase phase)? onPhase;

  /// Sem ele, o tablet não pede CPF nem PIN.
  final CustomerPinApi? pinApi;

  /// Quanto o pedido do cliente espera o operador, e quanto a resposta fica no tablet.
  final Duration askFor;
  final Duration answerFor;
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

  // Identificação do cliente: só na memória, e nunca no log.
  CustomerStep _step = CustomerStep.none;
  Timer? _stepTimer;
  String? _cpf;
  String? _pinOperator;
  String? _customerId;
  String _customerRef = '';
  bool _answering = false;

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
    _followCustomer();
    listener.listen(_accept, onError: (Object error) => logger?.warn('Tela do cliente: falha na rede', fields: {'err': '$error'}));
    controller.addListener(_onSale);
    _beat = Timer.periodic(heartbeat, (_) => _ping());
  }

  Future<void> _stop() async {
    controller.removeListener(_onSale);
    _beat?.cancel();
    _doneTimer?.cancel();
    _stepTimer?.cancel();
    _step = CustomerStep.none;
    _cpf = null;
    _pinOperator = null;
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
        if (_step != CustomerStep.none) _setStep(CustomerStep.none);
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

  /// CPF que o cliente informou, à espera do operador (null sem pedido).
  String? get requestedCpf => _cpf == null ? null : formatInvoiceDocument(_cpf!);

  /// O CPF à espera do operador veio do "CPF na nota" (já está na nota; falta só identificar o cadastro).
  bool get requestedOnInvoice => _cpf != null && _cpf == controller.cart.invoiceDocument;

  /// O cliente pode pôr o CPF na nota pelo tablet: caixa aberto, venda com NFC-e.
  bool get _canInvoiceDocument =>
      _attended && cashierStatusOf(controller) == CashierStatus.open && !controller.quoteMode && controller.cart.fiscalModel == '65';

  /// O cliente está escolhendo o PIN no tablet.
  bool get choosingPin => _step == CustomerStep.newPin;

  /// No autoatendimento não há operador: o cliente confirmaria o próprio pedido.
  bool get _attended => controller.screen != 'self_service';

  /// O operador pode pedir um PIN novo: tablet conectado e cliente na venda.
  bool get canAskPin =>
      pinApi != null && _attended && connected && !choosingPin && controller.cart.customer != null && cashierStatusOf(controller) == CashierStatus.open;

  bool get _canIdentify =>
      pinApi != null &&
      _attended &&
      controller.customers != null &&
      _step != CustomerStep.waiting &&
      _step != CustomerStep.newPin &&
      cashierStatusOf(controller) == CashierStatus.open &&
      controller.cart.customer == null &&
      !controller.cart.locked &&
      !controller.paying;

  void _setStep(CustomerStep step, [Duration? until]) {
    _stepTimer?.cancel();
    _stepTimer = null;
    _step = step;
    if (step != CustomerStep.waiting) _cpf = null;
    if (step != CustomerStep.newPin) _pinOperator = null;
    if (until != null) _stepTimer = Timer(until, () => _setStep(CustomerStep.none));
    _changed();
    if (!_disposed) _push();
  }

  /// O operador confirma: procura o cliente do CPF e põe na venda.
  Future<void> acceptCpf() async {
    final cpf = _cpf;
    final service = controller.customers;
    if (cpf == null || service == null || controller.busy || _answering) return;
    _answering = true;
    _changed();
    var step = CustomerStep.none;
    try {
      final found = await service.search(cpf);
      // Desistiu, venceu ou a venda mudou enquanto procurava.
      if (_cpf != cpf) return;
      if (found.customers.length != 1) {
        step = found.online ? CustomerStep.notFound : CustomerStep.offline;
      } else if (controller.cart.customer != null || controller.cart.locked || controller.paying || cashierStatusOf(controller) != CashierStatus.open) {
        step = CustomerStep.refused;
      } else {
        await controller.selectCustomer(found.customers.single.id);
        if (_cpf != cpf) return;
        if (controller.cart.customer == null) step = CustomerStep.offline;
      }
      _setStep(step, step == CustomerStep.none ? null : answerFor);
    } on ApiException {
      if (_cpf == cpf) _setStep(CustomerStep.offline, answerFor);
    } finally {
      _answering = false;
      _changed();
    }
  }

  void refuseCpf() {
    // CPF na nota: recusar só não identifica; o CPF continua na nota.
    if (requestedOnInvoice) return _setStep(CustomerStep.none);
    if (_cpf != null) _setStep(CustomerStep.refused, answerFor);
  }

  /// Pede ao cliente para escolher o PIN no tablet. [operatorId]: quem responde (a central confere).
  void askPin(String operatorId) {
    if (!canAskPin) return;
    _setStep(CustomerStep.newPin, askFor);
    _pinOperator = operatorId;
  }

  void cancelPin() {
    if (choosingPin) _setStep(CustomerStep.none);
  }

  /// O que o cliente fez no tablet. Nada daqui vai para o log.
  Future<void> _request(SecureChannel channel, Map<String, dynamic> message) async {
    if (!identical(channel, _tablet)) return;
    switch (message['t']) {
      case 'cpf':
        final cpf = message['cpf'];
        if (!_canIdentify || cpf is! String || !RegExp(r'^\d{11}$').hasMatch(cpf) || !isValidCpf(cpf)) return;
        _cpf = cpf;
        _setStep(CustomerStep.waiting, askFor);
      // CPF ou CNPJ na nota: entra direto (quem digita é o próprio cliente). Com cadastro, o operador
      // pode identificar o cliente na venda.
      case 'document':
        final document = message['document'];
        if (!_canInvoiceDocument || document is! String) return;
        if (!(document.length == 11 ? isValidCpf(document) : document.length == 14 && RegExp(r'^\d{14}$').hasMatch(document) && isValidCnpj(document))) return;
        if (controller.setInvoiceDocument(document) != null) return;
        final service = controller.customers;
        if (!_canIdentify || service == null) return;
        try {
          final found = await service.search(document);
          if (found.customers.length == 1 && _canIdentify && controller.cart.invoiceDocument == document) {
            _cpf = document;
            _setStep(CustomerStep.waiting, askFor);
          }
        } on ApiException {
          // Sem a busca, fica só a nota.
        }
      case 'noDocument':
        if (controller.asksInvoiceDocument) controller.skipInvoiceDocument();
      case 'cancel':
        if (_step == CustomerStep.waiting || choosingPin) _setStep(CustomerStep.none);
      case 'pin' || 'newPin':
        await _pin(channel, message);
    }
  }

  Future<void> _pin(SecureChannel channel, Map<String, dynamic> message) async {
    final api = pinApi;
    final customer = controller.cart.customer;
    final pin = message['pin'];
    final ref = message['ref'];
    final fresh = message['t'] == 'newPin';
    final operatorId = _pinOperator;
    if (api == null || customer == null || pin is! String || pin.length > 12 || ref != _customerRef || _answering) return;
    if (cashierStatusOf(controller) != CashierStatus.open || (fresh && (!choosingPin || operatorId == null))) return;
    _answering = true;
    Map<String, Object?> reply;
    try {
      if (fresh) {
        await api.savePin(operatorId: operatorId!, customerId: customer.id, pin: pin);
        reply = {'t': 'pinSaved', 'ref': ref};
        logger?.info('PIN do cliente gravado');
      } else {
        reply = {'t': 'balances', 'ref': ref, 'data': await api.balances(customerId: customer.id, pin: pin)};
      }
    } on ApiException catch (error) {
      final code = const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
      final shown = ErrorDisplay.fromCode(code);
      reply = {'t': 'fail', 'ref': ref, 'code': code, 'message': shown.message, 'action': shown.action};
      logger?.info('Tela do cliente: pedido recusado', fields: {'error_code': code});
    } finally {
      _answering = false;
    }
    if (fresh && reply['t'] == 'pinSaved' && choosingPin) _setStep(CustomerStep.none);
    // O cliente ou o tablet mudou enquanto a central respondia: a resposta não sai.
    if (identical(channel, _tablet) && ref == _customerRef && controller.cart.customer?.id == customer.id) await _send(channel, reply);
  }

  /// Cliente da venda mudou: código novo, e o que estava pendente acaba.
  void _followCustomer() {
    final id = cashierStatusOf(controller) == CashierStatus.open ? controller.cart.customer?.id : null;
    if (id == _customerId) return;
    _customerId = id;
    _customerRef = id == null ? '' : randomToken(9);
    if (choosingPin) _setStep(CustomerStep.none);
    _changed();
  }

  Future<void> _serve(SecureChannel channel) async {
    _dropTablet();
    _tablet = channel;
    _lastSent = null;
    _changed();
    _push();
    while (true) {
      final message = await channel.receive();
      if (message == null) return;
      // Sem esperar: uma consulta lenta não segura a leitura.
      unawaited(_request(channel, message));
    }
  }

  void _dropTablet() {
    final old = _tablet;
    _tablet = null;
    old?.close();
    // O pedido era do tablet que saiu.
    if (old != null && _step != CustomerStep.none && !_disposed) _setStep(CustomerStep.none);
  }

  void _onSale() {
    _followCustomer();
    // O operador saiu, pagou ou já escolheu outro cliente: o CPF pedido não vale mais.
    if (_cpf != null && !_answering && (controller.cart.customer != null || controller.paying || cashierStatusOf(controller) != CashierStatus.open)) {
      _setStep(CustomerStep.none);
    }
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
        final shown = displayStateOf(
          controller, done: _done, customerRef: _customerRef, step: _step, canIdentify: _canIdentify, appUrl: downloadUrl ?? '', canInvoiceDocument: _canInvoiceDocument,
        );
        onPhase?.call(shown.phase);
        final state = shown.toJson();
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
