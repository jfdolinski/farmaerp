import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/format.dart';
import 'package:staff_app/screens.dart';

import 'fakes.dart';

// Suri Equipe (Etapa 6, entrega 4): entrada, sessão guardada, versão mínima, metas e comissões.

void main() {
  late FakeApi api;
  late MemoryStore store;
  late AppController controller;

  Future<void> open(WidgetTester tester, {String? token, String version = '0.1.0'}) async {
    store = MemoryStore(token);
    controller = AppController(api: api, store: store, version: version, devices: MemoryDeviceStore(), biometrics: FakeBiometrics(), locator: FakeLocator());
    // Chave nova a cada abertura: o app recomeça do zero, como ao abrir no celular.
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester) async {
    await tester.enterText(find.byKey(const Key('login-email')), ' ana@loja.com ');
    await tester.enterText(find.byKey(const Key('login-password')), 'segredo-123');
    await tester.tap(find.byKey(const Key('login-submit')));
    await tester.pumpAndSettle();
  }

  setUp(() => api = FakeApi());

  testWidgets('sem sessão, pede e-mail e senha; ao entrar, guarda a sessão e mostra o início', (tester) async {
    await open(tester);
    expect(find.byKey(const Key('login-email')), findsOneWidget);
    await enter(tester);
    expect(api.calls, ['login ana@loja.com']);
    expect(store.token, 'token-1');
    expect(find.text('Olá, Ana Vendedora'), findsOneWidget);
    // Sem as permissões de gestão, os atalhos falam das metas e comissões da própria pessoa.
    expect(find.text('Minhas metas'), findsOneWidget);
    expect(find.text('Minhas comissões'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Versão 0.1.0'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('Versão 0.1.0'), findsOneWidget);
  });

  testWidgets('senha errada mostra o erro da central com o código, e nada é guardado', (tester) async {
    api.loginError = const AppFailure('FA401', 'E-mail ou senha incorretos.', 'Confira os dados.', traceId: '01a240b7-fde5');
    await open(tester);
    await enter(tester);
    expect(find.text('E-mail ou senha incorretos.'), findsOneWidget);
    expect(find.text('Código FA401 · Ref. 01a240b7'), findsOneWidget);
    expect(store.token, isNull);
    expect(find.byKey(const Key('login-email')), findsOneWidget);
  });

  /// O Android entrega ao app aberto o endereço do QR Code lido pela câmera.
  Future<void> pushLink(WidgetTester tester, String location) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(MethodCall('pushRouteInformation', {'location': location})),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  testWidgets('código da retaguarda digitado: entra, guarda a sessão e mostra o início', (tester) async {
    await open(tester);
    expect(find.byKey(const Key('login-code')), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('login-code-toggle')));
    await tester.tap(find.byKey(const Key('login-code-toggle')));
    await tester.pumpAndSettle();
    // Vazio não chama a central.
    await tester.ensureVisible(find.byKey(const Key('login-code-submit')));
    await tester.tap(find.byKey(const Key('login-code-submit')));
    await tester.pumpAndSettle();
    expect(api.calls, isEmpty);
    await tester.enterText(find.byKey(const Key('login-code')), ' k7qm-2xrp ');
    await tester.tap(find.byKey(const Key('login-code-submit')));
    await tester.pumpAndSettle();
    expect(api.calls, ['link k7qm-2xrp']);
    expect(store.token, 'token-link');
    expect(find.text('Olá, Ana Vendedora'), findsOneWidget);
  });

  testWidgets('código que não vale mais mostra o erro da central, e nada é guardado', (tester) async {
    api.linkError = const AppFailure('FA561', 'Este código de vínculo não vale mais.', 'Gere um código novo em Minha conta, na retaguarda, e tente de novo.');
    await open(tester);
    await tester.ensureVisible(find.byKey(const Key('login-code-toggle')));
    await tester.tap(find.byKey(const Key('login-code-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('login-code')), 'K7QM2XRP');
    await tester.ensureVisible(find.byKey(const Key('login-code-submit')));
    await tester.tap(find.byKey(const Key('login-code-submit')));
    await tester.pumpAndSettle();
    expect(find.text('Este código de vínculo não vale mais.'), findsOneWidget);
    expect(store.token, isNull);
    expect(find.byKey(const Key('login-email')), findsOneWidget);
  });

  testWidgets('QR Code de vínculo lido com o app na tela de entrada: entra sem digitar nada', (tester) async {
    await open(tester);
    await pushLink(tester, '/vincular?codigo=K7QM2XRP');
    expect(api.calls, ['link K7QM2XRP']);
    expect(store.token, 'token-link');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
  });

  testWidgets('QR Code de vínculo abrindo o app fechado: espera a abertura e entra', (tester) async {
    tester.platformDispatcher.defaultRouteNameTestValue = '/vincular?codigo=K7QM2XRP';
    addTearDown(tester.platformDispatcher.clearDefaultRouteNameTestValue);
    await open(tester);
    expect(api.calls, ['link K7QM2XRP']);
    expect(store.token, 'token-link');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
  });

  testWidgets('com alguém já dentro, o QR Code de vínculo não troca de conta; outro endereço é ignorado', (tester) async {
    await open(tester, token: 'token-0');
    await pushLink(tester, '/vincular?codigo=K7QM2XRP');
    expect(api.calls, isEmpty);
    expect(store.token, 'token-0');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
    expect(controller.receiveLink('/outra-coisa?codigo=K7QM2XRP'), isFalse);
    expect(controller.receiveLink('/vincular'), isFalse);
  });

  testWidgets('com sessão guardada, abre direto no início; sair apaga a sessão', (tester) async {
    api.permissions = const ['sales.view', 'commissions.view'];
    await open(tester, token: 'token-0');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
    expect(find.text('Metas'), findsOneWidget);
    expect(find.text('Comissões'), findsOneWidget);
    await tester.tap(find.byKey(const Key('logout')));
    await tester.pumpAndSettle();
    expect(store.token, isNull);
    expect(api.calls, ['push-remove token-0', 'logout token-0']);
    expect(find.byKey(const Key('login-email')), findsOneWidget);
  });

  testWidgets('sessão vencida volta para a entrada com o aviso; sem internet, mantém a sessão e deixa tentar de novo', (tester) async {
    api.meError = expired;
    await open(tester, token: 'token-0');
    expect(find.text('Sua sessão expirou.'), findsOneWidget);
    expect(store.token, isNull);

    api.meError = AppFailure.unavailable;
    await open(tester, token: 'token-0');
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
    expect(store.token, 'token-0');
    api.meError = null;
    await tester.tap(find.byKey(const Key('retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
  });

  testWidgets('abaixo da versão mínima, só o aviso para atualizar; sem resposta sobre a versão, segue', (tester) async {
    api.min = '0.2.0';
    await open(tester, token: 'token-0');
    expect(find.text('Este app precisa ser atualizado.'), findsOneWidget);
    expect(find.text('Código FA543'), findsOneWidget);
    expect(find.byKey(const Key('home-greeting')), findsNothing);

    await open(tester, token: 'token-0', version: '0.2.0');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);

    api.minError = AppFailure.unavailable;
    await open(tester, token: 'token-0');
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
  });

  testWidgets('senha a trocar: confere a repetição, mostra o erro da central e, trocada, entra', (tester) async {
    api.mustChange = true;
    await open(tester);
    await enter(tester);
    expect(find.byKey(const Key('password-current')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('password-current')), 'segredo-123');
    await tester.enterText(find.byKey(const Key('password-new')), 'outra-senha-456');
    await tester.enterText(find.byKey(const Key('password-again')), 'outra-senha-457');
    await tester.tap(find.byKey(const Key('password-submit')));
    await tester.pumpAndSettle();
    expect(find.text('A nova senha e a repetição estão diferentes.'), findsOneWidget);
    expect(api.calls, isNot(contains('password')));

    api.passwordError = const AppFailure('FA409', 'A senha atual está incorreta.', 'Confira a senha atual e tente novamente.');
    await tester.enterText(find.byKey(const Key('password-again')), 'outra-senha-456');
    await tester.tap(find.byKey(const Key('password-submit')));
    await tester.pumpAndSettle();
    expect(find.text('A senha atual está incorreta.'), findsOneWidget);

    api.passwordError = null;
    await tester.tap(find.byKey(const Key('password-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home-greeting')), findsOneWidget);
  });

  testWidgets('metas: as da pessoa primeiro, com atingido, percentual e quanto falta; mudar o mês busca de novo', (tester) async {
    api.revenue = {
      'sellers': [
        {'seller_id': sellerId, 'name': 'Ana Vendedora', 'branch_name': 'Loja Centro', 'goal': 10000, 'achieved': 2500, 'pct': 25, 'projection': 9000},
        {'seller_id': otherId, 'name': 'Bruno', 'branch_name': 'Loja Centro', 'goal': null, 'achieved': 100, 'pct': null, 'projection': 0},
      ],
      'branches': [
        {'branch_id': 'b1', 'name': 'Loja Centro', 'goal': 50000, 'achieved': 51000, 'pct': 102, 'projection': 90000},
      ],
    };
    api.targetList = {
      'targets': [
        {'kind': 'product', 'measure': 'quantity', 'product_name': 'Dipirona 500 mg', 'seller_id': sellerId, 'seller_name': 'Ana Vendedora',
         'branch_name': 'Loja Centro', 'amount': 40, 'achieved': 12.5, 'pct': 31.25, 'per_day_left': 1.5, 'projection': 38},
        {'kind': 'manufacturer', 'measure': 'revenue', 'manufacturer': 'Nivea', 'seller_id': null, 'seller_name': null,
         'branch_name': 'Loja Centro', 'amount': 2000, 'achieved': 500, 'pct': 25, 'per_day_left': 55.56, 'projection': 1900},
      ],
    };
    await open(tester, token: 'token-0');
    await tester.tap(find.byKey(const Key('home-targets')));
    await tester.pumpAndSettle();
    final month = Month.current();
    expect(api.calls, ['targets ${month.key}', 'revenue ${month.key}']);
    expect(find.text('Minhas metas'), findsOneWidget);
    expect(find.text('Filial e equipe'), findsOneWidget);
    expect(find.text('R\$ 2.500,00 de R\$ 10.000,00'), findsOneWidget);
    expect(find.text('Produto: Dipirona 500 mg'), findsOneWidget);
    expect(find.text('12,5 un. de 40 un.'), findsOneWidget);
    expect(find.text('31,3%'), findsOneWidget);
    expect(find.text('Faltam 1,5 un. por dia até o fim do mês.'), findsOneWidget);
    // Vendedor sem meta de faturamento não aparece.
    expect(find.textContaining('Bruno'), findsNothing);
    await tester.scrollUntilVisible(find.text('Fabricante: Nivea (faturamento)'), 200);
    expect(find.text('Meta batida.'), findsOneWidget);

    await tester.scrollUntilVisible(find.byKey(const Key('month-previous')), -200, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('month-previous')));
    await tester.pumpAndSettle();
    expect(api.calls.last, 'revenue ${month.previous.key}');
    expect(find.text(month.previous.label), findsOneWidget);
  });

  testWidgets('metas: sem acesso ao painel, mostra só as outras metas; sem nenhuma, avisa', (tester) async {
    api.revenueError = forbidden;
    await open(tester, token: 'token-0');
    await tester.tap(find.byKey(const Key('home-targets')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('targets-empty')), findsOneWidget);
    expect(find.byKey(const Key('failure')), findsNothing);
  });

  testWidgets('metas: erro da central aparece com "tentar de novo"; sessão vencida volta para a entrada', (tester) async {
    api.targetsError = AppFailure.unavailable;
    await open(tester, token: 'token-0');
    await tester.tap(find.byKey(const Key('home-targets')));
    await tester.pumpAndSettle();
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
    api.targetsError = null;
    await tester.tap(find.byKey(const Key('retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('targets-empty')), findsOneWidget);

    api.targetsError = expired;
    await tester.tap(find.byKey(const Key('month-next')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('login-email')), findsOneWidget);
    expect(find.text('Sua sessão expirou.'), findsOneWidget);
    expect(store.token, isNull);
  });

  testWidgets('comissões: total do mês, vendedores e o extrato venda a venda', (tester) async {
    api.summary = {
      'total': {'sold': 1500, 'returned': 100, 'commission': 42.5},
      'sellers': [
        {'seller_id': sellerId, 'name': 'Ana Vendedora', 'sold': 1500, 'returned': 100, 'commission': 42.5, 'sales': 9},
      ],
      'view_all': false,
    };
    api.statement = {
      'seller': {'id': sellerId, 'name': 'Ana Vendedora'},
      'total': {'sold': 1500, 'returned': 100, 'commission': 42.5, 'entries': 2},
      'truncated': false,
      'entries': [
        {'id': 'e1', 'kind': 'sale', 'occurred_at': '2026-12-04T13:05:00Z', 'sale_code': '1-000012', 'product_name': 'Dipirona 500 mg',
         'base_amount': 100, 'rate': 3, 'amount': 3},
        {'id': 'e2', 'kind': 'return', 'occurred_at': '2026-12-05T13:05:00Z', 'sale_code': '1-000012', 'product_name': 'Dipirona 500 mg',
         'base_amount': -50, 'rate': 3, 'amount': -1.5},
      ],
    };
    await open(tester, token: 'token-0');
    await tester.tap(find.byKey(const Key('home-commissions')));
    await tester.pumpAndSettle();
    final month = Month.current();
    expect(api.calls, ['commissions ${month.firstDay} ${month.lastDay}']);
    expect(find.byKey(const Key('commission-total')), findsOneWidget);
    expect(find.text('R\$ 42,50'), findsNWidgets(2));
    expect(find.text('Vendido: R\$ 1.500,00 · Devolvido: R\$ 100,00'), findsNWidgets(2));

    await tester.tap(find.byKey(const Key('commission-seller-$sellerId')));
    await tester.pumpAndSettle();
    expect(api.calls.last, 'statement $sellerId ${month.firstDay} ${month.lastDay}');
    expect(find.text('Ana Vendedora · ${month.label}'), findsOneWidget);
    expect(find.text('Venda 1-000012 · Dipirona 500 mg'), findsOneWidget);
    expect(find.text('04/12 10:05 · R\$ 100,00 a 3%'), findsOneWidget);
    expect(find.text('Devolução 1-000012 · Dipirona 500 mg'), findsOneWidget);
    expect(find.text('-R\$ 1,50'), findsOneWidget);
  });

  testWidgets('comissões: mês sem nada avisa', (tester) async {
    await open(tester, token: 'token-0');
    await tester.tap(find.byKey(const Key('home-commissions')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('commissions-empty')), findsOneWidget);
    expect(find.byType(GoalCard), findsNothing);
  });
}
