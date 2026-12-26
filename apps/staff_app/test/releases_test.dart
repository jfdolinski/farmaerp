import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/device.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/releases.dart';

import 'fakes.dart';

// Suri Equipe (Etapa 6, entrega 5): pedidos de liberação no app, com a senha ou com a digital/rosto.

const requestId = '019a0000-0000-7000-8000-0000000000a1';
const otherRequest = '019a0000-0000-7000-8000-0000000000a2';
const revoked = AppFailure('FA544', 'Este aparelho não está autorizado a liberar.', 'Ative de novo a liberação por digital neste aparelho, confirmando a sua senha.');

Map<String, dynamic> pendingRequest({String id = requestId, bool covers = true, DateTime? expiresAt}) => {
  'id': id,
  'status': 'pending',
  'operation': 'Vender com estoque negativo',
  'description': 'Venda sem estoque: Dipirona 500 mg',
  'requesterName': 'Bruno Caixa',
  'branchName': 'Loja Centro',
  'terminalName': 'Caixa 1',
  'limitName': 'Desconto na venda',
  'unit': 'percent',
  'value': 30,
  'coversLimit': covers,
  'expiresAt': (expiresAt ?? DateTime.now().add(const Duration(minutes: 4, seconds: 30))).toUtc().toIso8601String(),
};

void main() {
  late FakeApi api;
  late MemoryDeviceStore devices;
  late FakeBiometrics biometrics;
  late FakeAlerter alerter;
  late AppController controller;

  Future<void> open(WidgetTester tester, {DeviceKey? device}) async {
    devices = MemoryDeviceStore(device);
    controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: devices,
      biometrics: biometrics,
      locator: FakeLocator(),
      alerter: alerter,
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
  }

  Future<void> openReleases(WidgetTester tester, {DeviceKey? device}) async {
    await open(tester, device: device);
    await tester.tap(find.byKey(const Key('home-releases')));
    await tester.pumpAndSettle();
  }

  Future<void> typePassword(WidgetTester tester, [String password = 'segredo-123']) async {
    await tester.enterText(find.byKey(const Key('confirm-password')), password);
    await tester.tap(find.byKey(const Key('confirm-submit')));
    await tester.pumpAndSettle();
  }

  const mine = (userId: sellerId, id: '019a0000-0000-7000-8000-0000000000d1', key: 'chave-do-aparelho');

  setUp(() {
    api = FakeApi();
    biometrics = FakeBiometrics();
    alerter = FakeAlerter();
  });

  test('tempo que resta e valor do pedido', () {
    final now = DateTime.utc(2026, 12, 4, 13);
    expect(timeLeft('2026-12-04T13:04:32Z', now), '4:32');
    expect(timeLeft('2026-12-04T13:00:05Z', now), '0:05');
    expect(timeLeft('2026-12-04T12:59:00Z', now), '0:00');
    expect(timeLeft(null, now), '');
    expect(releaseValue({'value': 30, 'unit': 'percent', 'limitName': 'Desconto na venda'}), 'Desconto na venda: 30%');
    expect(releaseValue({'value': 500, 'unit': 'money', 'limitName': 'Sangria'}), 'Sangria: R\$ 500,00');
    expect(releaseValue({'value': null}), '');
  });

  test('a chave nova do aparelho tem o formato que a central aceita e não se repete', () {
    final key = newDeviceKey();
    expect(key, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
    expect(newDeviceKey(), isNot(key));
    expect(newDeviceId(), matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
  });

  testWidgets('o início mostra quantos pedidos aguardam; pedido novo toca o aviso uma vez', (tester) async {
    await open(tester);
    expect(find.text('Nenhum pedido aguardando a sua resposta.'), findsOneWidget);
    expect(alerter.alerts, 0);

    api.releases = {'pending': [pendingRequest()], 'recent': []};
    await tester.pump(releasePollInterval);
    await tester.pumpAndSettle();
    expect(find.text('1 pedido aguardando a sua resposta.'), findsOneWidget);
    expect(alerter.alerts, 1);
    // O mesmo pedido na consulta seguinte não toca de novo; outro pedido toca.
    await tester.pump(releasePollInterval);
    expect(alerter.alerts, 1);
    api.releases = {'pending': [pendingRequest(), pendingRequest(id: otherRequest)], 'recent': []};
    await tester.pump(releasePollInterval);
    await tester.pumpAndSettle();
    expect(find.text('2 pedidos aguardando a sua resposta.'), findsOneWidget);
    expect(alerter.alerts, 2);
  });

  testWidgets('com o app no fundo, para de consultar; ao voltar, consulta na hora', (tester) async {
    await open(tester);
    final before = api.releaseQueries;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(releasePollInterval * 3);
    expect(api.releaseQueries, before);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(api.releaseQueries, before + 1);
  });

  testWidgets('sem aparelho autorizado, aprovar pede a senha', (tester) async {
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    await openReleases(tester);
    expect(find.text('Vender com estoque negativo'), findsOneWidget);
    expect(find.text('Venda sem estoque: Dipirona 500 mg'), findsOneWidget);
    expect(find.text('Desconto na venda: 30%'), findsOneWidget);
    expect(find.text('Bruno Caixa · Loja Centro · Caixa 1'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('release-left-$requestId'))).data, matches(RegExp(r'^4:\d\d$')));

    await tester.tap(find.byKey(const Key('release-approve-$requestId')));
    await tester.pumpAndSettle();
    await typePassword(tester);
    expect(api.answers, [
      {'id': requestId, 'approve': true, 'reason': null, 'password': 'segredo-123', 'deviceId': null, 'deviceKey': null},
    ]);
    expect(biometrics.reasons, isEmpty);
    expect(find.text('Liberação aprovada.'), findsOneWidget);
    expect(find.byKey(const Key('releases-empty')), findsOneWidget);
  });

  testWidgets('recusar exige o motivo', (tester) async {
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    await openReleases(tester);
    await tester.tap(find.byKey(const Key('release-deny-$requestId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('deny-submit')));
    await tester.pumpAndSettle();
    expect(find.text('Diga o motivo: é o que o caixa vai ver.'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('deny-reason')), ' Desconto alto demais ');
    await tester.tap(find.byKey(const Key('deny-submit')));
    await tester.pumpAndSettle();
    await typePassword(tester);
    expect(api.answers.single, containsPair('reason', 'Desconto alto demais'));
    expect(api.answers.single, containsPair('approve', false));
    expect(find.text('Pedido recusado.'), findsOneWidget);
  });

  testWidgets('recusar já vem com o motivo padrão e oferece os outros', (tester) async {
    api.reasons = [
      {'reason': 'FORA DA POLÍTICA DA LOJA', 'places': ['release.deny'], 'default_places': ['release.deny']},
      {'reason': 'FALE COM O GERENTE', 'places': ['*'], 'default_places': <String>[]},
      {'reason': 'PRODUTO VENCIDO', 'places': ['stock.movement'], 'default_places': <String>[]},
    ];
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    await openReleases(tester);
    await tester.tap(find.byKey(const Key('release-deny-$requestId')));
    await tester.pumpAndSettle();
    String typed() => tester.widget<TextField>(find.byKey(const Key('deny-reason'))).controller!.text;
    expect(typed(), 'FORA DA POLÍTICA DA LOJA');
    await tester.tap(find.byKey(const Key('deny-reason')));
    await tester.pumpAndSettle();
    expect(find.text('PRODUTO VENCIDO'), findsNothing);
    await tester.tap(find.text('FALE COM O GERENTE'));
    await tester.pumpAndSettle();
    expect(typed(), 'FALE COM O GERENTE');
    await tester.tap(find.byKey(const Key('deny-submit')));
    await tester.pumpAndSettle();
    await typePassword(tester);
    expect(api.answers.single, containsPair('reason', 'FALE COM O GERENTE'));
  });

  testWidgets('sem os motivos da central, recusar é só digitar', (tester) async {
    api.reasonsError = AppFailure.unexpected;
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    await openReleases(tester);
    await tester.tap(find.byKey(const Key('release-deny-$requestId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('deny-reason')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reason-option-other')), findsNothing);
    expect(find.text('Diga o motivo: é o que o caixa vai ver.'), findsNothing);
  });

  testWidgets('limite que não cobre o valor: só dá para recusar', (tester) async {
    api.releases = {'pending': [pendingRequest(covers: false)], 'recent': []};
    await openReleases(tester);
    expect(find.byKey(const Key('release-limit-$requestId')), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('release-approve-$requestId'))).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(find.byKey(const Key('release-deny-$requestId'))).onPressed, isNotNull);
  });

  testWidgets('ativar a digital confirma a senha, guarda a chave no aparelho e passa a liberar sem senha', (tester) async {
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    await openReleases(tester);
    expect(find.text('Liberar com a digital ou o rosto'), findsOneWidget);
    await tester.tap(find.byKey(const Key('biometric-enable')));
    await tester.pumpAndSettle();
    await typePassword(tester);
    final device = api.registered.single;
    expect(device.password, 'segredo-123');
    expect(device.name, 'Celular Android');
    expect(devices.device, (userId: sellerId, id: device.id, key: device.key));
    expect(find.text('Digital ou rosto ativos neste aparelho'), findsOneWidget);

    await tester.tap(find.byKey(const Key('release-approve-$requestId')));
    await tester.pumpAndSettle();
    expect(biometrics.reasons, ['Confirme para aprovar a liberação']);
    expect(api.answers.single, {'id': requestId, 'approve': true, 'reason': null, 'password': null, 'deviceId': device.id, 'deviceKey': device.key});
    expect(find.byKey(const Key('confirm-password')), findsNothing);
    expect(find.text('Liberação aprovada.'), findsOneWidget);
  });

  testWidgets('celular sem digital nem rosto não ativa; senha errada mostra o erro da central', (tester) async {
    biometrics.has = false;
    await openReleases(tester);
    await tester.tap(find.byKey(const Key('biometric-enable')));
    await tester.pumpAndSettle();
    await typePassword(tester);
    expect(find.text('A digital ou o rosto não estão disponíveis neste celular.'), findsOneWidget);
    expect(api.registered, isEmpty);
    await tester.tap(find.byKey(const Key('failure-close')));
    await tester.pumpAndSettle();

    biometrics.has = true;
    api.registerError = const AppFailure('FA409', 'A senha atual está incorreta.', 'Confira a senha atual e tente novamente.');
    await tester.tap(find.byKey(const Key('biometric-enable')));
    await tester.pumpAndSettle();
    await typePassword(tester, 'errada');
    expect(find.text('A senha atual está incorreta.'), findsOneWidget);
    expect(devices.device, isNull);
  });

  testWidgets('digital não reconhecida: nada é enviado e a senha resolve', (tester) async {
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    biometrics.recognized = false;
    await openReleases(tester, device: mine);
    await tester.tap(find.byKey(const Key('release-approve-$requestId')));
    await tester.pumpAndSettle();
    expect(api.answers, isEmpty);
    expect(find.text('A digital ou o rosto não foram reconhecidos.'), findsOneWidget);
    await typePassword(tester);
    expect(api.answers.single, containsPair('password', 'segredo-123'));
    expect(api.answers.single, containsPair('deviceId', null));
  });

  testWidgets('aparelho que deixou de valer na central: apaga a chave e cai na senha', (tester) async {
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    api.answerError = revoked;
    await openReleases(tester, device: mine);
    await tester.tap(find.byKey(const Key('release-approve-$requestId')));
    await tester.pumpAndSettle();
    expect(devices.device, isNull);
    expect(find.text('Liberar com a digital ou o rosto'), findsOneWidget);
    api.answerError = null;
    await typePassword(tester);
    expect(api.answers.last, containsPair('password', 'segredo-123'));
    expect(find.byKey(const Key('releases-empty')), findsOneWidget);
  });

  testWidgets('a chave guardada por outra pessoa não vale para quem entrou', (tester) async {
    await openReleases(tester, device: (userId: otherId, id: mine.id, key: mine.key));
    expect(controller.device, isNull);
    expect(find.byKey(const Key('biometric-enable')), findsOneWidget);
  });

  testWidgets('pedido que venceu ou já foi respondido mostra o erro e a lista se acerta', (tester) async {
    api.releases = {'pending': [pendingRequest()], 'recent': []};
    api.answerError = const AppFailure('FA536', 'Este pedido de liberação já foi respondido.', 'Atualize a lista de pedidos.');
    await openReleases(tester, device: mine);
    api.releases = {'pending': [], 'recent': []};
    await tester.tap(find.byKey(const Key('release-approve-$requestId')));
    await tester.pumpAndSettle();
    expect(find.text('Este pedido de liberação já foi respondido.'), findsOneWidget);
    expect(devices.device, isNotNull);
    await tester.tap(find.byKey(const Key('failure-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('releases-empty')), findsOneWidget);
  });

  testWidgets('remover o aparelho avisa a central e apaga a chave; sair do app também', (tester) async {
    await openReleases(tester, device: mine);
    await tester.tap(find.byKey(const Key('biometric-disable')));
    await tester.pumpAndSettle();
    expect(api.revoked, [mine.id]);
    expect(devices.device, isNull);
    expect(find.byKey(const Key('biometric-enable')), findsOneWidget);

    await open(tester, device: mine);
    await tester.tap(find.byKey(const Key('logout')));
    await tester.pumpAndSettle();
    expect(api.revoked, [mine.id, mine.id]);
    expect(devices.device, isNull);
    expect(api.calls, contains('logout token-0'));
  });

  testWidgets('respondidos recentes aparecem com quem respondeu e o motivo; erro da consulta deixa tentar de novo', (tester) async {
    api.releases = {
      'pending': [],
      'recent': [
        {...pendingRequest(id: otherRequest), 'status': 'denied', 'answeredByName': 'Ana Vendedora', 'answeredAt': '2026-12-04T13:05:00Z', 'reason': 'Desconto alto demais'},
      ],
    };
    await openReleases(tester);
    expect(find.text('Vender com estoque negativo · Recusado'), findsOneWidget);
    expect(find.textContaining('Respondido por Ana Vendedora em 04/12 10:05'), findsOneWidget);
    expect(find.textContaining('Motivo: Desconto alto demais'), findsOneWidget);

    api.releasesError = AppFailure.unavailable;
    await tester.pump(releasePollInterval);
    await tester.pumpAndSettle();
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
    api.releasesError = null;
    await tester.tap(find.byKey(const Key('retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('failure')), findsNothing);
  });
}
