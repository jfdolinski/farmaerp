import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/push.dart';
import 'package:staff_app/releases.dart';
import 'package:staff_app/support.dart';

import 'fakes.dart';

// Suri Equipe: aviso com o app fechado (mensagem do suporte e pedido de liberação).

void main() {
  late FakeApi api;
  late FakePush push;
  late AppController controller;

  Future<void> open(WidgetTester tester, {String? token = 'token-0'}) async {
    controller = AppController(
      api: api,
      store: MemoryStore(token),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      media: FakeMedia(),
      push: push,
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
  }

  List<String> pushCalls() => api.calls.where((call) => call.startsWith('push')).toList();

  setUp(() {
    api = FakeApi()..permissions = const ['support.chat'];
    push = FakePush();
  });

  testWidgets('ao entrar, o aparelho informa o endereço de aviso; se o Android trocar, informa o novo', (tester) async {
    await open(tester);
    expect(pushCalls(), ['push token-0 endereco-do-aparelho']);
    push.addresses.add('endereco-novo');
    await tester.pumpAndSettle();
    expect(pushCalls(), ['push token-0 endereco-do-aparelho', 'push token-0 endereco-novo']);
  });

  testWidgets('sem sessão nada é informado; aparelho sem aviso ou central fora não atrapalham o app', (tester) async {
    await open(tester, token: null);
    expect(push.starts, 0);
    expect(pushCalls(), isEmpty);

    push.address = null;
    await open(tester);
    expect(push.starts, 1);
    expect(pushCalls(), isEmpty);
    expect(find.byKey(const Key('home-support')), findsOneWidget);

    push.address = 'endereco-do-aparelho';
    api.pushError = AppFailure.unavailable;
    await open(tester);
    expect(pushCalls(), isEmpty);
    expect(find.byKey(const Key('home-support')), findsOneWidget);
    expect(controller.failure, isNull);
  });

  testWidgets('notificações desligadas: o início mostra e leva às configurações; ligadas, o aparelho é registrado', (tester) async {
    push
      ..isBlocked = true
      ..address = null;
    await open(tester);
    expect(find.byKey(const Key('push-blocked')), findsOneWidget);
    expect(pushCalls(), isEmpty);
    await tester.tap(find.byKey(const Key('push-settings')));
    expect(push.settingsOpened, 1);

    // Voltou sem ligar: continua o aviso e nada é pedido de novo.
    controller.setForeground(false);
    controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(push.starts, 1);
    expect(find.byKey(const Key('push-blocked')), findsOneWidget);

    push
      ..isBlocked = false
      ..address = 'endereco-do-aparelho';
    controller.setForeground(false);
    controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('push-blocked')), findsNothing);
    expect(pushCalls(), ['push token-0 endereco-do-aparelho']);

    // Já registrado: voltar ao app não registra outra vez.
    controller.setForeground(false);
    controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(pushCalls(), hasLength(1));
  });

  testWidgets('endereço que não chegou à central vai na volta ao app', (tester) async {
    api.pushError = AppFailure.unavailable;
    await open(tester);
    expect(pushCalls(), isEmpty);
    api.pushError = null;
    controller.setForeground(false);
    controller.setForeground(true);
    await tester.pumpAndSettle();
    expect(pushCalls(), ['push token-0 endereco-do-aparelho']);
  });

  testWidgets('tocar no aviso do suporte abre a conversa; no de liberação, os pedidos', (tester) async {
    await open(tester);
    push.taps.add(pushSupport);
    await tester.pumpAndSettle();
    expect(find.byType(SupportScreen), findsOneWidget);

    // Outro aviso com uma tela aberta: troca a tela, sem empilhar.
    push.taps.add(pushRelease);
    await tester.pumpAndSettle();
    expect(find.byType(ReleasesScreen), findsOneWidget);
    expect(find.byType(SupportScreen), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const Key('home-releases')), 200, scrollable: find.byType(Scrollable).first);
    expect(find.byKey(const Key('home-releases')), findsOneWidget);
  });

  testWidgets('aviso que abriu o app fechado leva direto à tela', (tester) async {
    push.initial = pushSupport;
    await open(tester);
    expect(find.byType(SupportScreen), findsOneWidget);
  });

  testWidgets('sem a permissão do suporte, o toque no aviso não abre a conversa', (tester) async {
    api.permissions = const [];
    await open(tester);
    push.taps.add(pushSupport);
    await tester.pumpAndSettle();
    expect(find.byType(SupportScreen), findsNothing);
    push.taps.add('tipo-desconhecido');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home-releases')), findsOneWidget);
  });

  testWidgets('aviso recebido com o app aberto atualiza os selos na hora', (tester) async {
    await open(tester);
    api.supportUnreadCount = 1;
    push.arrivals.add(pushSupport);
    await tester.pumpAndSettle();
    expect(find.text('1 mensagem nova do suporte.'), findsOneWidget);
  });

  testWidgets('ao sair, o aparelho deixa de receber antes de a sessão ser encerrada', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('logout')));
    await tester.pumpAndSettle();
    final calls = api.calls.where((call) => call.startsWith('push') || call.startsWith('logout')).toList();
    expect(calls, ['push token-0 endereco-do-aparelho', 'push-remove token-0', 'logout token-0']);
    // Aviso tocado sem ninguém dentro do app não abre tela nenhuma.
    push.taps.add(pushSupport);
    await tester.pumpAndSettle();
    expect(find.byType(SupportScreen), findsNothing);
  });
}
