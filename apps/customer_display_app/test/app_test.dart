import 'package:customer_display/customer_display.dart';
import 'package:customer_display_app/app.dart';
import 'package:customer_display_app/device.dart';
import 'package:customer_display_app/format.dart';
import 'package:customer_display_app/screens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Links implements LinkStore {
  @override
  Future<List<DisplayLink>> load() async => [];
  @override
  Future<void> save(List<DisplayLink> links) async {}
}

class _Session extends DisplaySession {
  _Session(void Function() onChange) : super(store: _Links(), onChange: onChange);

  final calls = <String>[];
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

DisplayItem item(String name, {int discount = 0}) =>
    DisplayItem(name: name, quantityMilli: 2000, unitCents: 1000, discountCents: discount, totalCents: 2000 - discount);

void main() {
  late _Session session;
  Future<String?> Function() scan = () async => null;
  final offer = PairingOffer(cashierId: 'caixa', hosts: ['10.0.0.1'], port: 1, keyId: 'par-1', secret: randomToken(32));

  Future<void> open(WidgetTester tester, {Size size = const Size(1280, 800)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(CustomerDisplayApp(
      store: _Links(),
      scan: () => scan(),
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
    for (final text in ['Vitamina C', '2 × R\$ 10,00', 'Desconto de R\$ 1,50', 'Você economiza']) {
      expect(find.text(text), findsOneWidget);
    }
    expect(tester.widget<Text>(find.byKey(const Key('sale-total'))).data, 'R\$ 18,50');
    expect(find.text('Falta pagar'), findsNothing);

    session.emit(LinkStatus.connected, DisplayState(
      phase: DisplayPhase.paying, items: [item('Vitamina C')], totalCents: 2000,
      payments: const [(label: 'Pix', cents: 500)], remainingCents: 1500,
    ));
    await tester.pump();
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

  testWidgets('queda some com a venda na hora; o botão de parear só aparece depois de 15 segundos', (tester) async {
    await open(tester);
    session.emit(LinkStatus.connected, DisplayState(phase: DisplayPhase.sale, items: [item('Vitamina C')]));
    await tester.pump();
    session.emit(LinkStatus.searching);
    await tester.pump();
    expect(find.text('Vitamina C'), findsNothing);
    expect(find.text('Procurando o caixa…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 14));
    expect(find.byKey(const Key('waiting-pair')), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const Key('waiting-pair')), findsOneWidget);
    session.emit(LinkStatus.connected, const DisplayState());
    session.emit(LinkStatus.searching);
    await tester.pump();
    expect(find.byKey(const Key('waiting-pair')), findsNothing);
    await tester.pump(const Duration(seconds: 16));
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

  test('valores e quantidades', () {
    expect([money(0), money(5), money(123456789), money(-150)], ['R\$ 0,00', 'R\$ 0,05', 'R\$ 1.234.567,89', '-R\$ 1,50']);
    expect([quantity(1000), quantity(1500), quantity(125)], ['1', '1,5', '0,125']);
  });

  test('guarda estragada vale como sem caixa', () {
    expect([decodeLinks(null), decodeLinks('x'), decodeLinks('[{}]'), decodeLinks('{}')], everyElement(isEmpty));
  });
}
