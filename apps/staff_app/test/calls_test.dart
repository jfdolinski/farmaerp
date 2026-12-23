import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/calls.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/push.dart';

import 'fakes.dart';

// Suri Equipe: chamadas de áudio e vídeo com o suporte.

void main() {
  late FakeApi api;
  late FakeCallEngine engine;
  late FakeAlerter alerter;
  late FakePush push;
  late AppController controller;

  Future<void> open(WidgetTester tester, {bool enterSupport = true}) async {
    controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      alerter: alerter,
      media: FakeMedia(),
      push: push,
      callEngine: () => engine,
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    if (!enterSupport) return;
    await tester.ensureVisible(find.byKey(const Key('home-support')));
    await tester.tap(find.byKey(const Key('home-support')));
    await tester.pumpAndSettle();
  }

  /// Uma consulta da chamada à central.
  Future<void> tick(WidgetTester tester) async {
    await tester.pump(callPollInterval);
    await tester.pump();
  }

  String status(WidgetTester tester) => tester.widget<Text>(find.byKey(const Key('call-status'))).data!;

  setUp(() {
    api = FakeApi()
      ..permissions = const ['support.chat']
      ..supportStatus = 'attending'
      ..supportAttendant = 'Carla';
    engine = FakeCallEngine();
    alerter = FakeAlerter();
    push = FakePush();
  });

  testWidgets('os botões de chamada só aparecem com um atendente na conversa', (tester) async {
    api.supportStatus = 'waiting';
    await open(tester);
    expect(find.byKey(const Key('support-call-audio')), findsNothing);
    expect(find.byKey(const Key('support-call-video')), findsNothing);
  });

  testWidgets('ligar por áudio: chama, o suporte atende, os recados de conexão vão e voltam, e desligar encerra', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pump();
    await tester.pump();
    expect(engine.log, ['prepare audio']);
    expect(api.calls, contains('call-start audio'));
    expect(status(tester), 'Chamando o suporte…');
    expect(find.text('Suporte · Carla'), findsOneWidget);

    // Ainda tocando: nada de conexão.
    await tick(tester);
    expect(engine.log, ['prepare audio']);

    // O suporte atendeu: este lado abre a ligação e manda a oferta.
    api.currentCall!['status'] = 'active';
    await tick(tester);
    expect(engine.log, ['prepare audio', 'connect stun:apoio.exemplo:3478', 'offer']);
    expect(api.callSent, [(kind: 'offer', payload: 'oferta-do-celular')]);
    expect(status(tester), 'Conectando…');

    // Caminho de rede que chega antes da resposta espera por ela.
    api.callSignals.add({'seq': 11, 'kind': 'candidate', 'payload': '{"candidate":"a"}'});
    await tick(tester);
    expect(engine.log, isNot(contains('candidate {"candidate":"a"}')));
    api.callSignals.add({'seq': 12, 'kind': 'answer', 'payload': 'resposta-do-suporte'});
    api.callSignals.add({'seq': 13, 'kind': 'candidate', 'payload': '{"candidate":"b"}'});
    await tick(tester);
    expect(engine.log.sublist(3), ['remote-answer resposta-do-suporte', 'candidate {"candidate":"a"}', 'candidate {"candidate":"b"}']);
    // Nada é aplicado duas vezes.
    await tick(tester);
    expect(engine.log.where((entry) => entry.startsWith('candidate')).length, 2);

    // Os caminhos deste celular seguem para o outro lado.
    engine.localCandidates.add('{"candidate":"meu"}');
    await tester.pump();
    await tester.pump();
    expect(api.callSent.last, (kind: 'candidate', payload: '{"candidate":"meu"}'));

    engine.links.add(CallLink.connected);
    await tester.pump();
    await tester.pump();
    expect(status(tester), '0:00');
    await tester.tap(find.byKey(const Key('call-mute')));
    await tester.tap(find.byKey(const Key('call-speaker')));
    await tester.pump();
    expect(engine.log, containsAll(['muted true', 'speaker true']));
    expect(find.byKey(const Key('call-camera')), findsNothing);

    await tester.tap(find.byKey(const Key('call-end')));
    await tester.pumpAndSettle();
    expect(api.calls, contains('call-end'));
    expect(engine.log.last, 'close');
    expect(find.byType(CallScreen), findsNothing);
    expect(controller.activeCall, isNull);
  });

  testWidgets('chamada de vídeo mostra os dois vídeos e os botões da câmera', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('support-call-video')));
    await tester.pump();
    await tester.pump();
    expect(engine.log, ['prepare video']);
    api.currentCall!['status'] = 'active';
    await tick(tester);
    engine.links.add(CallLink.connected);
    await tester.pump();
    await tester.pump();
    expect(find.text('vídeo do suporte'), findsOneWidget);
    expect(find.text('vídeo deste celular'), findsOneWidget);
    await tester.tap(find.byKey(const Key('call-camera')));
    await tester.pump();
    expect(engine.log, contains('camera false'));
    expect(find.text('vídeo deste celular'), findsNothing);
    await tester.tap(find.byKey(const Key('call-switch')));
    expect(engine.log, contains('switch'));
    await tester.tap(find.byKey(const Key('call-end')));
    await tester.pumpAndSettle();
  });

  testWidgets('sem microfone a chamada nem começa; a central recusando, a tela explica', (tester) async {
    engine.prepareError = AppFailure.callMediaDenied;
    await open(tester);
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pumpAndSettle();
    expect(find.text('O app não tem acesso ao microfone ou à câmera do celular.'), findsOneWidget);
    expect(find.textContaining('FA250'), findsOneWidget);
    expect(api.calls.where((call) => call.startsWith('call-')), isEmpty);
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();

    engine = FakeCallEngine();
    api.callStartError = const AppFailure('FA247', 'Já existe uma chamada em andamento nesta conversa.', 'Encerre a chamada atual antes de ligar de novo.');
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pumpAndSettle();
    expect(find.text('Já existe uma chamada em andamento nesta conversa.'), findsOneWidget);
    expect(engine.log, ['prepare audio', 'close']);
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();
    expect(find.byType(CallScreen), findsNothing);
  });

  testWidgets('o suporte não atende, recusa ou a ligação não fecha: a tela diz o que houve', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pump();
    await tester.pump();
    api.currentCall!['status'] = 'missed';
    await tick(tester);
    expect(status(tester), 'O suporte não atendeu.');
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();

    engine = FakeCallEngine();
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pump();
    await tester.pump();
    api.currentCall!['status'] = 'declined';
    await tick(tester);
    expect(status(tester), 'O suporte recusou a chamada.');
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();

    // Atendida, mas a ligação direta não fechou no prazo: encerra dos dois lados.
    engine = FakeCallEngine();
    api.calls.clear();
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pump();
    await tester.pump();
    api.currentCall!['status'] = 'active';
    await tick(tester);
    await tester.pump(callConnectTimeout);
    await tester.pump();
    expect(find.text('Não foi possível conectar a chamada.'), findsOneWidget);
    expect(api.calls, contains('call-end'));
    expect(engine.log.last, 'close');
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();
  });

  testWidgets('o suporte liga: o celular toca, a pessoa atende e responde à oferta', (tester) async {
    await open(tester, enterSupport: false);
    api.currentCall = {'id': 'chamada-1', 'kind': 'video', 'status': 'ringing', 'fromSupport': true, 'agentName': 'Carla'};
    // O aviso chega com o app aberto: a consulta acha a chamada e abre a tela de atender.
    push.arrivals.add(pushCall);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(CallScreen), findsOneWidget);
    expect(status(tester), 'Chamada de vídeo do suporte');
    expect(alerter.alerts, 1);
    await tester.pump(callRingInterval);
    expect(alerter.alerts, 2);
    // A mesma chamada não abre outra tela nas consultas seguintes.
    await controller.refreshSupport();
    await tester.pump();
    expect(find.byType(CallScreen), findsOneWidget);

    await tester.tap(find.byKey(const Key('call-accept')));
    await tester.pump();
    await tester.pump();
    expect(api.calls, contains('call-answer true'));
    expect(engine.log, ['prepare video', 'connect stun:apoio.exemplo:3478', 'speaker true'].sublist(0, 2));
    // Atendeu: o toque para na hora, sem esperar o som terminar.
    expect(alerter.stops, 1);
    final ringsAfterAccept = alerter.alerts;
    api.callSignals.add({'seq': 5, 'kind': 'offer', 'payload': 'oferta-do-suporte'});
    await tick(tester);
    expect(engine.log, contains('remote-offer oferta-do-suporte'));
    expect(api.callSent, [(kind: 'answer', payload: 'resposta-do-celular')]);
    expect(alerter.alerts, ringsAfterAccept);
    engine.links.add(CallLink.connected);
    await tester.pump();
    await tester.pump();
    expect(find.text('vídeo do suporte'), findsOneWidget);

    // O suporte desligou.
    api.currentCall!['status'] = 'ended';
    await tick(tester);
    expect(status(tester), 'Chamada encerrada.');
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();
    expect(find.byType(CallScreen), findsNothing);
  });

  testWidgets('recusar avisa a central e fecha; chamada cancelada enquanto toca vira chamada perdida', (tester) async {
    await open(tester, enterSupport: false);
    api.currentCall = {'id': 'chamada-2', 'kind': 'audio', 'status': 'ringing', 'fromSupport': true, 'agentName': 'Carla'};
    await controller.refreshSupport();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(status(tester), 'Chamada de áudio do suporte');
    await tester.tap(find.byKey(const Key('call-decline')));
    await tester.pumpAndSettle();
    expect(api.calls, contains('call-end'));
    expect(engine.log, ['close']);
    expect(find.byType(CallScreen), findsNothing);

    engine = FakeCallEngine();
    api.currentCall = {'id': 'chamada-3', 'kind': 'audio', 'status': 'ringing', 'fromSupport': true, 'agentName': 'Carla'};
    await controller.refreshSupport();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    api.currentCall!['status'] = 'canceled';
    await tick(tester);
    expect(status(tester), 'Chamada perdida.');
    final rings = alerter.alerts;
    await tester.pump(callRingInterval);
    expect(alerter.alerts, rings);
    await tester.tap(find.byKey(const Key('call-close')));
    await tester.pumpAndSettle();
  });

  testWidgets('atender sem a permissão do microfone mantém a chamada tocando, com a explicação', (tester) async {
    engine.prepareError = AppFailure.callMediaDenied;
    await open(tester, enterSupport: false);
    api.currentCall = {'id': 'chamada-4', 'kind': 'audio', 'status': 'ringing', 'fromSupport': true, 'agentName': 'Carla'};
    await controller.refreshSupport();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('call-accept')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('call-failure')), findsOneWidget);
    expect(api.calls, isNot(contains('call-answer true')));
    expect(find.byKey(const Key('call-accept')), findsOneWidget);
    await tester.tap(find.byKey(const Key('call-decline')));
    await tester.pumpAndSettle();
  });

  testWidgets('voltar com a chamada na tela desliga, em vez de deixá-la escondida', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('support-call-audio')));
    await tester.pump();
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(api.calls, contains('call-end'));
    expect(find.byType(CallScreen), findsNothing);
  });
}
