import 'dart:async';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:test/test.dart';

void main() {
  final key = DisplayKey(id: 'a', secret: randomToken(32));

  /// Passa os bytes por um intermediário que pode alterá-los.
  Future<(SecureChannel, SecureChannel)> channels(DisplayKey client, DisplayKey server) async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = listener.first.then((s) => SecureChannel.accept(s, (id) => id == server.id ? server.secret : null));
    final socket = await Socket.connect(listener.address, listener.port);
    final results = await Future.wait<Object>([SecureChannel.connect(socket, client), accepted]);
    return (results[0] as SecureChannel, (results[1] as (SecureChannel, String)).$1);
  }

  test('os dois lados com o mesmo segredo conversam nos dois sentidos, em ordem', () async {
    final (tablet, pdv) = await channels(key, key);
    unawaited(tablet.send({'n': 1}));
    unawaited(tablet.send({'n': 2, 'texto': 'ação'}));
    expect(await pdv.receive(), {'n': 1});
    expect(await pdv.receive(), {'n': 2, 'texto': 'ação'});
    await pdv.send({'ok': true});
    expect(await tablet.receive(), {'ok': true});
    tablet.close();
    expect(await pdv.receive(), isNull);
    pdv.close();
  });

  test('segredo errado: a primeira mensagem não confere', () async {
    final (tablet, pdv) = await channels(DisplayKey(id: 'a', secret: randomToken(32)), key);
    await tablet.send({'t': 'hello'});
    await expectLater(pdv.receive(), throwsA(isA<ChannelException>()));
    tablet.close();
    pdv.close();
  });

  test('mensagem repetida e mensagem em claro são recusadas; o segredo não passa na rede', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = listener.first.then((s) => SecureChannel.accept(s, (_) => key.secret));
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <int>[];
    var replay = false;
    proxy.listen((inbound) async {
      final outbound = await Socket.connect(listener.address, listener.port);
      inbound.listen((data) {
        seen.addAll(data);
        outbound.add(data);
        if (replay) outbound.add(data);
      });
      outbound.listen(inbound.add);
    });
    final tablet = await SecureChannel.connect(await Socket.connect(proxy.address, proxy.port), key);
    final (pdv, _) = await accepted;
    replay = true;
    await tablet.send({'t': 'segredo-visivel'});
    expect((await pdv.receive())?['t'], 'segredo-visivel');
    await expectLater(pdv.receive(), throwsA(isA<ChannelException>()));
    final wire = String.fromCharCodes(seen);
    expect(wire, isNot(contains('segredo-visivel')));
    expect(wire, isNot(contains(key.secret)));
    tablet.close();
    pdv.close();
    await proxy.close();
  });

  test('quadro gigante e lixo na apresentação são recusados', () async {
    for (final bytes in [
      [0x7f, 0xff, 0xff, 0xff],
      [0, 0, 0, 2, 0x7b, 0x7d],
    ]) {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = listener.first.then((s) => SecureChannel.accept(s, (_) => key.secret));
      final socket = await Socket.connect(listener.address, listener.port);
      socket.add(bytes);
      await expectLater(accepted, throwsA(isA<ChannelException>()));
      socket.destroy();
    }
  });

  test('QR Code vai e volta; texto qualquer ou versão diferente é recusado', () {
    final offer = PairingOffer(cashierId: 'c', hosts: ['10.0.0.2'], port: 1, keyId: 'p', secret: randomToken(32));
    final read = PairingOffer.parse(offer.encode());
    expect([read.cashierId, read.hosts, read.port, read.keyId, read.secret], ['c', ['10.0.0.2'], 1, 'p', offer.secret]);
    expect(() => PairingOffer.parse('https://exemplo'), throwsFormatException);
    expect(() => PairingOffer.parse('suri-tela:e30'), throwsFormatException);
  });

  test('CPF na nota vai e volta; PDV antigo deixa tudo desligado', () {
    const state = DisplayState(invoiceDocument: '111.***.***-35', canInvoiceDocument: true, askInvoiceDocument: true);
    final back = DisplayState.fromJson(state.toJson().cast());
    expect((back.invoiceDocument, back.canInvoiceDocument, back.askInvoiceDocument), ('111.***.***-35', true, true));
    final old = DisplayState.fromJson({'phase': 'sale'});
    expect((old.invoiceDocument, old.canInvoiceDocument, old.askInvoiceDocument), ('', false, false));
  });

  test('Pix por QR Code vai e volta; sem Pix, nem vai no estado; PDV antigo deixa vazio', () {
    const state = DisplayState(phase: DisplayPhase.paying, pixCode: '00020126BR', pixCents: 1599, pixReceiver: 'Farmacia Exemplo');
    final back = DisplayState.fromJson(state.toJson().cast());
    expect((back.pixCode, back.pixCents, back.pixReceiver), ('00020126BR', 1599, 'Farmacia Exemplo'));
    expect(const DisplayState(phase: DisplayPhase.paying).toJson().containsKey('pix'), isFalse);
    final old = DisplayState.fromJson({'phase': 'paying'});
    expect((old.pixCode, old.pixCents, old.pixReceiver), ('', 0, ''));
  });

  test('CNPJ: dígitos verificadores', () {
    expect(isCnpj('11222333000181'), isTrue);
    expect(isCnpj('11222333000182'), isFalse);
    expect(isCnpj('11111111111111'), isFalse);
    expect(isCnpj('1122233300018'), isFalse);
    expect(isCnpj('11144477735'), isFalse);
  });

  test('estado com campo novo, faltando ou fase desconhecida não quebra o app antigo', () {
    final state = DisplayState.fromJson({'phase': 'nova', 'items': [{'name': 'A', 'x': 1}, 3], 'novo': true});
    expect([state.phase, state.items.single.name, state.totalCents], [DisplayPhase.idle, 'A', 0]);
    const full = DisplayState(phase: DisplayPhase.paying, totalCents: 5, payments: [(label: 'PIX', cents: 5)]);
    expect(DisplayState.fromJson(full.toJson().cast()).payments.single, (label: 'PIX', cents: 5));
  });
}
