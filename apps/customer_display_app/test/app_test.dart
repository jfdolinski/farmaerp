import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:customer_display_app/app.dart';
import 'package:customer_display_app/device.dart';
import 'package:customer_display_app/errors.dart';
import 'package:customer_display_app/format.dart';
import 'package:customer_display_app/screens.dart';
import 'package:customer_display_app/update.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Links implements LinkStore {
  @override
  Future<List<DisplayLink>> load() async => [];
  @override
  Future<void> save(List<DisplayLink> links) async {}
}

class _Device extends DeviceApp {
  int closed = 0;
  final installs = <String>[];
  Object? installError;
  String current = '0.1.8';
  String dir = '';

  @override
  Future<String> version() async => current;
  @override
  Future<String> cacheDir() async => dir;
  @override
  Future<void> install(String path) async {
    installs.add(path);
    if (installError != null) throw installError!;
  }

  @override
  Future<void> close() async => closed++;

  int taps = 0;
  final sounds = <String>[];

  /// Como num tablet que recusa o som.
  bool mute = false;

  @override
  Future<void> tap() async {
    taps++;
    if (mute) throw PlatformException(code: 'mute');
  }

  @override
  Future<void> saleDoneSound() async => sounds.add('done');
  @override
  Future<void> cashierOpenSound() async => sounds.add('open');
}

class _Session extends DisplaySession {
  _Session(void Function() onChange) : super(store: _Links(), onChange: onChange);

  final calls = <String>[];
  final sent = <Map<String, Object?>>[];

  @override
  Future<void> send(Map<String, Object?> message) async => sent.add(message);
  Object? pairError;

  void emit(LinkStatus next, [DisplayState? sale]) {
    status = next;
    state = sale;
    onChange();
  }

  @override
  void start() => calls.add('start');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> pair(PairingOffer offer) async {
    calls.add('pair ${offer.cashierId}');
    if (pairError != null) throw pairError!;
  }
}

/// Leva o endereço protegido ao servidor de teste.
class _Local implements HttpClient {
  _Local(this.port);

  final int port;
  final _client = HttpClient();

  @override
  set connectionTimeout(Duration? value) {}
  @override
  Future<HttpClientRequest> getUrl(Uri url) => _client.getUrl(url.replace(scheme: 'http', host: '127.0.0.1', port: port));
  @override
  void close({bool force = false}) => _client.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Ready extends AppUpdater {
  _Ready(this.tap, [void Function() onChange = _none]) : super(onChange: onChange);

  static void _none() {}
  final void Function() tap;

  @override
  Future<void> install() async => tap();
}

DisplayItem item(String name, {int discount = 0}) =>
    DisplayItem(name: name, quantityMilli: 2000, unitCents: 1000, discountCents: discount, totalCents: 2000 - discount);

void main() {
  late _Session session;
  late _Device device;
  late _Ready update;
  Future<String?> Function() scan = () async => null;
  final offer = PairingOffer(cashierId: 'caixa', hosts: ['10.0.0.1'], port: 1, keyId: 'par-1', secret: randomToken(32));

  Future<void> open(WidgetTester tester, {Size size = const Size(1280, 800)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(CustomerDisplayApp(
      store: _Links(),
      scan: () => scan(),
      device: device = _Device(),
      updater: (onChange) => update = _Ready(() {}, onChange),
      session: (onChange) => session = _Session(onChange),
    ));
  }

  setUp(() => scan = () async => null);

  testWidgets('caixa livre, venda, pagamento e conclusão', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState(store: 'Farmácia Teste'));
    await tester.pump();
    expect(find.text('Farmácia Teste'), findsOneWidget);

    session.emit(LinkStatus.connected, DisplayState(
      phase: DisplayPhase.sale, items: [item('Vitamina C', discount: 150)], subtotalCents: 2000, discountCents: 150, totalCents: 1850,
    ));
    await tester.pump();
    for (final text in ['Vitamina C', '2 × R\$ 10,00', 'Desconto de R\$ 1,50', 'Subtotal', 'Você economizou']) {
      expect(find.text(text), findsOneWidget);
    }
    // A economia fica em destaque, numa faixa própria, logo abaixo do Subtotal.
    expect(tester.widget<Text>(find.byKey(const Key('sale-savings-value'))).data, 'R\$ 1,50');
    expect(tester.getTopLeft(find.text('Subtotal')).dy, lessThan(tester.getTopLeft(find.byKey(const Key('sale-savings'))).dy));
    expect(tester.widget<Text>(find.byKey(const Key('sale-total'))).data, 'R\$ 18,50');
    expect(find.text('Falta pagar'), findsNothing);

    session.emit(LinkStatus.connected, DisplayState(
      phase: DisplayPhase.paying, items: [item('Vitamina C')], totalCents: 2000,
      payments: const [(label: 'Pix', cents: 500)], remainingCents: 1500,
    ));
    await tester.pump();
    // Sem desconto, nem Subtotal nem economia.
    expect(find.byKey(const Key('sale-savings')), findsNothing);
    expect(find.text('Subtotal'), findsNothing);
    expect([find.text('Pix').evaluate().length, find.text('Falta pagar').evaluate().length], [1, 1]);
    expect(find.text('R\$ 15,00'), findsOneWidget);
    // Os valores ficam alinhados à direita do painel (1280 menos a margem).
    for (final value in [money(1500), money(500)]) {
      expect(tester.getTopRight(find.text(value)).dx, closeTo(1252, 1));
    }

    session.emit(LinkStatus.connected, const DisplayState(phase: DisplayPhase.done, totalCents: 2000, changeCents: 300));
    await tester.pump();
    expect(find.text('Obrigado pela compra!'), findsOneWidget);
    expect(find.text('Seu troco R\$ 3,00'), findsOneWidget);
  });

  testWidgets('Pix por QR Code: o QR em tela cheia com o valor e quem recebe; sem Pix, volta à venda', (tester) async {
    await open(tester);
    final paying = DisplayState(phase: DisplayPhase.paying, items: [item('Vitamina C')], totalCents: 2000, remainingCents: 2000);
    session.emit(LinkStatus.connected, DisplayState(
      phase: DisplayPhase.paying, items: [item('Vitamina C')], totalCents: 2000, remainingCents: 2000,
      pixCode: '00020126580014br.gov.bcb.pix', pixCents: 2000, pixReceiver: 'Farmacia Exemplo',
    ));
    await tester.pump();
    expect(find.byKey(const Key('pix-qr')), findsOneWidget);
    expect(find.text('Pague com Pix'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('pix-value'))).data, 'R\$ 20,00');
    expect(find.text('Para Farmacia Exemplo'), findsOneWidget);
    // QR grande e quadrado: metade do lado menor da tela (800), com a margem branca.
    expect(tester.getSize(find.byKey(const Key('pix-qr'))), const Size(432, 432));

    session.emit(LinkStatus.connected, paying);
    await tester.pump();
    expect(find.byKey(const Key('pix-qr')), findsNothing);
    expect(find.text('Falta pagar'), findsOneWidget);
  });

  testWidgets('o último item fica à vista numa venda longa', (tester) async {
    await open(tester);
    DisplayState sale(int count) => DisplayState(
      phase: DisplayPhase.sale,
      items: [for (var i = 1; i <= count; i++) item('Produto $i ${i.isEven ? 'com um nome bem comprido ' * 4 : ''}', discount: i % 3 * 10)],
    );
    session.emit(LinkStatus.connected, sale(40));
    await tester.pumpAndSettle();
    expect(find.textContaining('Produto 40').hitTestable(), findsOneWidget);
    session.emit(LinkStatus.connected, sale(41));
    await tester.pumpAndSettle();
    expect(find.textContaining('Produto 41').hitTestable(), findsOneWidget);
  });

  testWidgets('cabe em tablet pequeno, em pé, com letra grande e com valores altos', (tester) async {
    for (final size in const [Size(1280, 800), Size(960, 540), Size(600, 960), Size(360, 640)]) {
      for (final scale in [1.0, 1.6]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await open(tester, size: size);
        session.emit(LinkStatus.connected, DisplayState(
          phase: DisplayPhase.paying, store: 'Farmácia com um nome muito comprido da loja do centro',
          items: [for (var i = 0; i < 12; i++) item('Produto comprido número $i', discount: 100)],
          subtotalCents: 123456789, discountCents: 1000, totalCents: 123455789,
          payments: [for (var i = 0; i < 6; i++) (label: 'Cartão de crédito parcelado $i', cents: 1234567)],
          remainingCents: 100, changeCents: 100,
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$size $scale');
        session.emit(LinkStatus.unpaired);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$size $scale sem caixa');
        await tester.pumpWidget(const SizedBox());
      }
    }
  });

  testWidgets('queda some com a venda na hora; em 15 segundos o app fecha, e a volta antes disso cancela', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, DisplayState(phase: DisplayPhase.sale, items: [item('Vitamina C')]));
    await tester.pump();
    session.emit(LinkStatus.searching);
    await tester.pump();
    expect(find.text('Vitamina C'), findsNothing);
    expect(find.text('Procurando o caixa…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 14));
    session.emit(LinkStatus.connected, const DisplayState());
    await tester.pump(const Duration(seconds: 20));
    expect(device.closed, 0);
    session.emit(LinkStatus.searching);
    await tester.pump(const Duration(seconds: 14));
    // Continuar procurando não recomeça a contagem.
    session.emit(LinkStatus.searching);
    expect(device.closed, 0);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 20));
    expect(device.closed, 1);
  });

  testWidgets('instalando a atualização não fecha; se o Android recusar, conta de novo', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState());
    update
      ..installing = true
      ..onChange();
    session.emit(LinkStatus.searching);
    await tester.pump(const Duration(seconds: 60));
    expect(device.closed, 0);
    update
      ..installing = false
      ..onChange();
    await tester.pump(const Duration(seconds: 16));
    expect(device.closed, 1);
  });

  testWidgets('aberto sem o caixa não fecha: mostra o botão de parear em 15 segundos', (tester) async {
    await open(tester);
    session.emit(LinkStatus.searching);
    await tester.pump(const Duration(seconds: 14));
    expect(find.byKey(const Key('waiting-pair')), findsNothing);
    await tester.pump(const Duration(seconds: 60));
    expect(find.byKey(const Key('waiting-pair')), findsOneWidget);
    expect(device.closed, 0);
  });

  testWidgets('em segundo plano não fecha; de volta, conta de novo', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState());
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    session.emit(LinkStatus.searching);
    await tester.pump(const Duration(seconds: 60));
    expect(device.closed, 0);
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump(const Duration(seconds: 14));
    expect(device.closed, 0);
    await tester.pump(const Duration(seconds: 2));
    expect(device.closed, 1);
  });

  testWidgets('lendo o código do caixa não fecha', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState());
    session.emit(LinkStatus.unpaired);
    await tester.pump();
    final reading = Completer<String?>();
    scan = () => reading.future;
    await tester.tap(find.byKey(const Key('waiting-pair')));
    await tester.pump(const Duration(seconds: 60));
    expect(device.closed, 0);
    reading.complete(null);
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    expect(device.closed, 1);
  });

  testWidgets('parear: lê o código, avisa os erros com o código do catálogo e volta a conectar', (tester) async {
    await open(tester);
    session.emit(LinkStatus.unpaired);
    await tester.pump();
    Future<void> tap() async {
      await tester.tap(find.byKey(const Key('waiting-pair')));
      await tester.pumpAndSettle();
    }

    await tap(); // voltou sem ler
    expect(find.byKey(const Key('waiting-error')), findsNothing);
    expect(session.calls.where((call) => call.startsWith('pair')), isEmpty);
    scan = () async => 'https://exemplo.com';
    await tap();
    expect(find.textContaining('(FA510)'), findsOneWidget);
    scan = () async => throw PlatformException(code: 'permission');
    await tap();
    expect(find.textContaining('(FA512)'), findsOneWidget);
    scan = () async => offer.encode();
    session.pairError = const ChannelException('x');
    await tap();
    expect(find.textContaining('(FA511)'), findsOneWidget);
    session.pairError = null;
    session.calls.clear();
    await tap();
    expect(session.calls, ['pair caixa', 'start']);
    expect(find.byKey(const Key('waiting-error')), findsNothing);
  });

  testWidgets('em segundo plano solta a conexão e, ao voltar, conecta', (tester) async {
    await open(tester);
    session.calls.clear();
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(session.calls, ['stop']);
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(session.calls, ['stop', 'start']);
  });

  testWidgets('o botão voltar não fecha a tela', (tester) async {
    final closed = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') closed.add(call);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await open(tester);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(closed, isEmpty);
    expect(find.byType(WaitingScreen), findsOneWidget);
  });

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.tap(find.byKey(Key(key)));
    await tester.pump();
  }

  Future<void> digits(WidgetTester tester, String text) async {
    for (final digit in text.split('')) {
      await tap(tester, 'digit-$digit');
    }
  }

  const known = DisplayState(customer: 'Maria', customerRef: 'r1');

  testWidgets('situação do caixa na tela sem venda', (tester) async {
    await open(tester);
    for (final (status, text) in [
      (CashierStatus.open, 'Caixa aberto'),
      (CashierStatus.blocked, 'Aguarde um momento'),
      (CashierStatus.closed, 'Caixa fechado.\nProcure outro caixa.'),
    ]) {
      session.emit(LinkStatus.connected, DisplayState(store: 'Loja', cashier: status));
      await tester.pump();
      expect(find.text(text), findsOneWidget);
      expect(find.byKey(const Key('customer-bar')), findsNothing);
      final band = tester.widget<Container>(find.byKey(const Key('idle-cashier')));
      expect((band.decoration! as BoxDecoration).color, switch (status) {
        CashierStatus.open => Tones.ok,
        CashierStatus.blocked => Tones.wait,
        CashierStatus.closed => Tones.error,
      });
    }
    // A loja e a versão, pequenas, no rodapé.
    expect(tester.widget<Text>(find.text('Loja')).style!.fontSize, lessThanOrEqualTo(16));
    expect(tester.widget<Text>(find.text('Versão 0.1.8')).style!.fontSize, lessThanOrEqualTo(16));
  });

  testWidgets('sons: venda concluída uma vez; aberto vindo de fechado ou de aguarde', (tester) async {
    await open(tester);
    Future<void> show(DisplayPhase phase, [CashierStatus cashier = CashierStatus.open]) async {
      session.emit(LinkStatus.connected, DisplayState(phase: phase, cashier: cashier));
      await tester.pump();
    }

    // Ao conectar, nada toca, nem com a venda já concluída.
    await show(DisplayPhase.done);
    await show(DisplayPhase.idle);
    expect(device.sounds, isEmpty);
    await show(DisplayPhase.sale);
    await show(DisplayPhase.paying);
    await show(DisplayPhase.done);
    await show(DisplayPhase.done);
    expect(device.sounds, ['done']);
    await show(DisplayPhase.idle, CashierStatus.blocked);
    await show(DisplayPhase.idle);
    expect(device.sounds, ['done', 'open']);
    // A conexão que cai e volta com o caixa aberto não toca.
    session.emit(LinkStatus.searching);
    await tester.pump();
    await show(DisplayPhase.idle);
    expect(device.sounds, ['done', 'open']);
    await show(DisplayPhase.idle, CashierStatus.closed);
    await show(DisplayPhase.idle, CashierStatus.blocked);
    session.emit(LinkStatus.searching);
    await tester.pump();
    expect(device.sounds, ['done', 'open']);
    await show(DisplayPhase.idle);
    await show(DisplayPhase.idle);
    expect(device.sounds, ['done', 'open', 'open']);
  });

  testWidgets('todo toque na tela toca e vibra; a tecla responde ao encostar, mesmo sem som', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState(canIdentify: true));
    await tester.pump();
    await tester.tapAt(const Offset(5, 5));
    expect(device.taps, 1);
    device.mute = true;
    await tester.tap(find.byKey(const Key('customer-cpf')));
    await tester.pump();
    final finger = await tester.startGesture(tester.getCenter(find.byKey(const Key('digit-7'))));
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('customer-digits'))).data, contains('7'));
    await finger.up();
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('customer-digits'))).data!.replaceAll(RegExp('[^0-9]'), ''), '7');
    expect(device.taps, 3);
    // O painel fecha sozinho com o dedo parado na tecla.
    final held = await tester.startGesture(tester.getCenter(find.byKey(const Key('digit-8'))));
    await tester.pump(const Duration(seconds: 31));
    expect(find.byKey(const Key('digit-8')), findsNothing);
    await held.up();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a versão aparece sem caixa e na conclusão, e não na venda', (tester) async {
    await open(tester);
    await tester.pump();
    expect(find.text('Versão 0.1.8'), findsOneWidget);
    session.emit(LinkStatus.connected, DisplayState(phase: DisplayPhase.sale, items: [item('Vitamina C')]));
    await tester.pump();
    expect(find.text('Versão 0.1.8'), findsNothing);
    session.emit(LinkStatus.connected, const DisplayState(phase: DisplayPhase.done));
    await tester.pump();
    expect(find.text('Versão 0.1.8'), findsOneWidget);
  });

  testWidgets('botão do cliente: branco na mesma cor da tela; na venda, dentro do painel do total', (tester) async {
    await open(tester);
    for (final (size, phase) in [
      (const Size(1280, 800), DisplayPhase.idle),
      (const Size(1280, 800), DisplayPhase.sale),
      (const Size(600, 1000), DisplayPhase.sale),
      (const Size(600, 1000), DisplayPhase.idle),
    ]) {
      tester.view.physicalSize = size;
      session.emit(LinkStatus.connected, DisplayState(phase: phase, store: 'Loja', canIdentify: true, items: [item('Vitamina C')]));
      await tester.pump();
      final bar = find.byKey(const Key('customer-bar'));
      expect(tester.widget<Container>(bar).color, Tones.ink);
      final button = tester.widget<FilledButton>(find.descendant(of: bar, matching: find.byType(FilledButton)));
      expect(button.style!.backgroundColor!.resolve({}), Tones.surface);
      if (phase == DisplayPhase.sale && size.width > 720) expect(tester.getSize(bar).width, lessThan(500));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('CPF na nota: CPF ou CNPJ, confere os dígitos e mostra o que vai na nota', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState(canIdentify: true, canInvoiceDocument: true));
    await tester.pump();
    expect(find.byKey(const Key('customer-cpf')), findsNothing);
    await tap(tester, 'customer-document');
    expect(find.text('CPF na nota?'), findsOneWidget);
    await digits(tester, '12345678900');
    await tap(tester, 'customer-ok');
    expect(find.textContaining('O CPF ou CNPJ é inválido.'), findsOneWidget);
    expect(session.sent, isEmpty);
    // CNPJ: 14 números, com a máscara.
    await digits(tester, '11222333000181');
    expect(find.text('11.222.333/0001-81'), findsOneWidget);
    await tap(tester, 'customer-ok');
    expect(session.sent, [{'t': 'document', 'document': '11222333000181'}]);
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true, invoiceDocument: '11.222.***/****-81'));
    await tester.pump();
    expect(find.text('CPF na nota: 11.222.***/****-81'), findsOneWidget);
    expect(find.text('Trocar o CPF da nota'), findsOneWidget);
    // O caixa fechou a NFC-e (orçamento, caixa fechado): o botão some.
    session.emit(LinkStatus.connected, const DisplayState(canIdentify: true));
    await tester.pump();
    expect(find.byKey(const Key('customer-document')), findsNothing);
    expect(find.byKey(const Key('customer-cpf')), findsOneWidget);
  });

  testWidgets('CPF na nota: o caixa pergunta no pagamento e o tablet abre sozinho', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true));
    await tester.pump();
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true, askInvoiceDocument: true));
    await tester.pump();
    expect(find.text('CPF na nota?'), findsOneWidget);
    await tap(tester, 'customer-close');
    expect(find.text('Não quero'), findsNothing);
    expect(session.sent, [{'t': 'noDocument'}]);
    // Respondida no caixa: o teclado fecha sem mandar nada.
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true));
    await tester.pump();
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true, askInvoiceDocument: true));
    await tester.pump();
    expect(find.text('Não quero'), findsOneWidget);
    await digits(tester, '111');
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true));
    await tester.pump();
    expect(find.text('CPF na nota?'), findsNothing);
    expect(session.sent, [{'t': 'noDocument'}]);
    // CPF digitado vai direto.
    session.emit(LinkStatus.connected, const DisplayState(canInvoiceDocument: true, askInvoiceDocument: true));
    await tester.pump();
    await digits(tester, '11144477735');
    await tap(tester, 'customer-ok');
    expect(session.sent.last, {'t': 'document', 'document': '11144477735'});
  });

  test('máscara do documento enquanto digita', () {
    expect(documentMask('111444'), '111.444');
    expect(documentMask('11144477735'), '111.444.777-35');
    expect(documentMask('112223330001'), '11.222.333/0001');
    expect(documentMask('11222333000181'), '11.222.333/0001-81');
  });

  testWidgets('CPF: confere os dígitos, manda uma vez e mostra a resposta do operador', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, const DisplayState(canIdentify: true));
    await tester.pump();
    await tap(tester, 'customer-cpf');
    await digits(tester, '12345678900');
    await tap(tester, 'customer-ok');
    expect(find.textContaining('O CPF ou CNPJ é inválido.'), findsOneWidget);
    expect(session.sent, isEmpty);
    await digits(tester, '11144477735');
    expect(find.text('111.444.777-35'), findsOneWidget);
    await tap(tester, 'customer-ok');
    expect(session.sent, [{'t': 'cpf', 'cpf': '11144477735'}]);
    expect(find.text('111.444.777-35'), findsNothing);
    session.emit(LinkStatus.connected, const DisplayState(step: CustomerStep.waiting));
    await tester.pump();
    expect(find.textContaining('o operador vai confirmar'), findsOneWidget);
    await tap(tester, 'customer-cancel');
    expect(session.sent.last, {'t': 'cancel'});
    session.emit(LinkStatus.connected, const DisplayState(step: CustomerStep.notFound, canIdentify: true));
    await tester.pump();
    expect(find.textContaining('CPF sem cadastro'), findsOneWidget);
  });

  testWidgets('saldos só com o PIN, somem em 30 segundos, com outro cliente, no fim da venda e sem conexão', (tester) async {
    await open(tester);
    Future<void> show() async {
      session.emit(LinkStatus.connected, known);
      await tester.pump();
      await tap(tester, 'customer-balances');
      await digits(tester, '2580');
      expect(find.text('2580'), findsNothing);
      await tap(tester, 'customer-ok');
      expect(session.sent.last, {'t': 'pin', 'pin': '2580', 'ref': 'r1'});
      session.onReply!({'t': 'balances', 'ref': 'outro', 'data': {'cashback': {'available': 1}}});
      await tester.pump();
      expect(find.text('Cashback disponível'), findsNothing);
      session.onReply!({
        't': 'balances', 'ref': 'r1',
        'data': {
          'cashback': {'available': 12.5, 'waiting': 0},
          'credit': {'limit': 300, 'available': 200, 'installments': [{'dueDate': '2026-12-20', 'amount': 100, 'overdue': false}]},
        },
      });
      await tester.pump();
      for (final text in ['R\$ 12,50', 'R\$ 300,00', 'R\$ 200,00', '20/12/2026', 'R\$ 100,00']) {
        expect(find.text(text), findsOneWidget);
      }
    }

    final gone = find.text('R\$ 12,50');
    await show();
    await tester.pump(const Duration(seconds: 29));
    expect(gone, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(gone, findsNothing);
    for (final next in [
      const DisplayState(customer: 'Ana', customerRef: 'r2'),
      const DisplayState(phase: DisplayPhase.done, customer: 'Maria', customerRef: 'r1'),
    ]) {
      await show();
      session.emit(LinkStatus.connected, next);
      await tester.pump();
      expect(gone, findsNothing);
      session.emit(LinkStatus.connected, known);
      await tester.pump();
      expect(gone, findsNothing);
    }
    await show();
    session.emit(LinkStatus.searching);
    await tester.pump();
    session.emit(LinkStatus.connected, known);
    await tester.pump();
    expect(gone, findsNothing);
    // Resposta que chega depois de o cliente sair não aparece.
    session.onReply!({'t': 'balances', 'ref': 'r1', 'data': {'cashback': {'available': 12.5}}});
    await tester.pump();
    expect(gone, findsNothing);
  });

  testWidgets('PIN errado mostra a mensagem do caixa; sem resposta avisa', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, known);
    await tester.pump();
    await tap(tester, 'customer-balances');
    await digits(tester, '2580');
    await tap(tester, 'customer-ok');
    session.onReply!({'t': 'fail', 'ref': 'r1', 'code': 'FA517', 'message': 'O PIN não confere.', 'action': 'Confira.'});
    await tester.pump();
    expect(find.text('O PIN não confere. Confira.'), findsOneWidget);
    await digits(tester, '2580');
    await tap(tester, 'customer-ok');
    await tester.pump(const Duration(seconds: 21));
    expect(find.textContaining('A consulta precisa de internet.'), findsOneWidget);
  });

  testWidgets('PIN novo: abre sozinho, pede duas vezes e avisa o caixa se o cliente desistir', (tester) async {
    await open(tester);
    const asking = DisplayState(customer: 'Maria', customerRef: 'r1', step: CustomerStep.newPin);
    session.emit(LinkStatus.connected, known);
    await tester.pump();
    session.emit(LinkStatus.connected, asking);
    await tester.pump();
    await digits(tester, '2580');
    await tap(tester, 'customer-ok');
    expect(find.text('Digite o PIN de novo'), findsOneWidget);
    await digits(tester, '2581');
    await tap(tester, 'customer-ok');
    expect(find.textContaining('Os dois PINs digitados são diferentes.'), findsOneWidget);
    expect(session.sent, isEmpty);
    for (var i = 0; i < 2; i++) {
      await digits(tester, '2580');
      await tap(tester, 'customer-ok');
    }
    expect(session.sent, [{'t': 'newPin', 'pin': '2580', 'ref': 'r1'}]);
    session.emit(LinkStatus.connected, known);
    await tester.pump();
    session.onReply!({'t': 'pinSaved', 'ref': 'r1'});
    await tester.pump();
    expect(find.text('PIN gravado'), findsOneWidget);
    session.emit(LinkStatus.connected, asking);
    await tester.pump();
    await tester.pump(const Duration(seconds: 61));
    expect(session.sent.last, {'t': 'cancel'});
  });

  testWidgets('teclado e saldos cabem em tela pequena com letra grande', (tester) async {
    for (final size in const [Size(1280, 800), Size(960, 540), Size(360, 640)]) {
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await open(tester, size: size);
      session.emit(LinkStatus.connected, DisplayState(
        phase: DisplayPhase.sale, items: [item('Vitamina C')], customer: 'Nome bem comprido', customerRef: 'r1',
      ));
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$size');
      await tap(tester, 'customer-balances');
      await digits(tester, '258036');
      await tap(tester, 'customer-ok');
      expect(tester.takeException(), isNull, reason: '$size');
      session.onReply!({'t': 'balances', 'ref': 'r1', 'data': {
        'cashback': {'available': 123456.78, 'waiting': 10},
        'credit': {'limit': 99999, 'available': 1, 'installments': [for (var i = 0; i < 20; i++) {'dueDate': '2026-12-20', 'amount': 1234.5, 'overdue': true}]},
      }});
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$size');
      await tester.pumpWidget(const SizedBox());
    }
  });

  test('CPF: dígitos', () {
    expect([isCpf('11144477735'), isCpf('11144477734'), isCpf('11111111111'), isCpf('111')], [true, false, false, false]);
  });

  group('atualização', () {
    const url = 'https://api.exemplo/app-cliente';
    late Directory dir;
    late HttpServer server;
    late _Device tablet;
    late List<int> apk;
    late Map<String, Object?> info;
    late List<String> asked;
    var changes = 0;

    setUp(() async {
      HttpOverrides.global = null; // o Flutter bloqueia a rede nos testes
      dir = Directory.systemTemp.createTempSync('atualiza');
      tablet = _Device()..dir = dir.path;
      apk = List.generate(5000, (index) => index % 251);
      info = {'version': '0.1.9', 'size': apk.length, 'sha256': await sha256Hex(Stream.value(apk))};
      asked = [];
      changes = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        asked.add(request.uri.path);
        request.response.add(request.uri.path.endsWith('/versao') ? utf8.encode(jsonEncode(info)) : apk);
        request.response.close();
      });
    });
    tearDown(() async {
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    });

    AppUpdater updater() =>
        AppUpdater(device: tablet, onChange: () => changes++, every: Duration.zero, client: () => _Local(server.port));

    test('baixa, confere e deixa pronta; não baixa duas vezes', () async {
      final update = updater();
      await update.check(url);
      expect([update.ready, changes], ['0.1.9', 1]);
      expect(File('${dir.path}/suri-cliente.apk').readAsBytesSync(), apk);
      await update.check(url);
      // O app reaberto aproveita o arquivo já baixado.
      final reopened = updater();
      await reopened.check(url);
      expect(reopened.ready, '0.1.9');
      expect(asked.where((path) => path == '/app-cliente'), hasLength(1));
      await update.install();
      expect(tablet.installs, ['${dir.path}/suri-cliente.apk']);
    });

    test('versão igual ou mais antiga, arquivo trocado, maior ou cortado e endereço sem proteção: nada', () async {
      Future<void> nothing([String address = url]) async {
        final update = updater();
        await update.check(address);
        expect(update.ready, isNull);
        await update.install();
        expect(tablet.installs, isEmpty);
      }

      await nothing('http://api.exemplo/app-cliente');
      expect(asked, isEmpty);
      for (final current in ['0.1.9', '0.1.10']) {
        tablet.current = current;
        await nothing();
      }
      expect(asked.toSet(), {'/app-cliente/versao'});
      tablet.current = '0.1.8';
      final good = apk;
      apk = [...good]..[10] = 99;
      await nothing();
      apk = [...good, 1];
      await nothing();
      apk = good.sublist(1);
      await nothing();
      expect(File('${dir.path}/suri-cliente.apk').existsSync(), isFalse);
    });

    test('recusa do Android vira mensagem e dá para tentar de novo', () async {
      final update = updater();
      await update.check(url);
      tablet.installError = PlatformException(code: 'permission');
      await update.install();
      expect([update.error, update.installing], [DisplayError.updatePermission, false]);
      tablet.installError = PlatformException(code: 'install');
      await update.install();
      expect(update.error, DisplayError.updateFailed);
      tablet.installError = null;
      await update.install();
      expect(update.error, isNull);
    });
  });

  testWidgets('botão Atualizar na tela sem venda', (tester) async {
    var installed = 0;
    final update = _Ready(() => installed++);
    Future<void> show(AppUpdater? updater) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(home: IdleScreen(store: 'Loja', cashier: CashierStatus.open, updater: updater)));
    }

    await show(update);
    expect(find.text('Atualização pronta'), findsOneWidget);
    await tester.tap(find.byKey(const Key('update-install')));
    expect(installed, 1);
    update.error = DisplayError.updatePermission;
    await show(update);
    expect(find.textContaining('(FA521)'), findsOneWidget);
    await show(null);
    expect(find.byKey(const Key('update-install')), findsNothing);
  });

  test('comparação das versões', () {
    expect(
      [isNewer('0.1.10', '0.1.9'), isNewer('0.2', '0.1.9'), isNewer('0.1.9', '0.1.9'), isNewer('0.1.8', '0.1.9'), isNewer('x', '0.1'), isNewer('1', '')],
      [true, true, false, false, false, false],
    );
  });

  test('valores e quantidades', () {
    expect([money(0), money(5), money(123456789), money(-150)], ['R\$ 0,00', 'R\$ 0,05', 'R\$ 1.234.567,89', '-R\$ 1,50']);
    expect([quantity(1000), quantity(1500), quantity(125)], ['1', '1,5', '0,125']);
    expect(quantity(350, byWeight: true), '0,350 kg');
  });

  test('guarda estragada vale como sem caixa', () {
    expect([decodeLinks(null), decodeLinks('x'), decodeLinks('[{}]'), decodeLinks('{}')], everyElement(isEmpty));
  });
}
