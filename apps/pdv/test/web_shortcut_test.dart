import 'dart:async';

import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cash_test.dart' show seeded, synced;
import 'cash_test.dart' as base;
import 'menu_helper.dart';
import 'pos_test.dart' show FakePrinter, hashFor;

// Botão Retaguarda do PDV (Ctrl+W), no rodapé do menu: só abre o endereço da retaguarda no navegador do
// computador (a pessoa entra com o próprio login), sem mexer na venda em andamento.

const url = 'https://retaguarda.teste/';

void main() {
  late PosController controller;
  late int asked;
  late List<Uri> opened;
  Object? failure;
  var answer = url;
  var browserOpens = true;

  setUpAll(() async {
    base.pin = await hashFor('2468');
  });

  PosController build({bool wired = true}) {
    final database = seeded();
    addTearDown(database.close);
    final now = synced.add(const Duration(minutes: 5));
    return PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      clock: () => now,
      webUrl: wired
          ? () async {
              asked++;
              if (failure != null) throw failure!;
              return answer;
            }
          : null,
      openBrowser: wired
          ? (target) async {
              opened.add(target);
              return browserOpens;
            }
          : null,
    );
  }

  setUp(() {
    asked = 0;
    opened = [];
    failure = null;
    answer = url;
    browserOpens = true;
    controller = build();
  });

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');

  test('sem ninguém no caixa, o botão não existe e não pede nada à central', () async {
    expect(controller.canOpenWeb, isFalse);
    await controller.openWeb();
    expect(asked, 0);
    expect(opened, isEmpty);
  });

  test('só abre o endereço da retaguarda no navegador, sem mexer na venda em andamento', () async {
    await controller.login('3', '2468');
    controller.openShift(10000);
    await controller.identifySeller('3', '2468');
    controller.scan('7890000000017');
    expect(controller.canOpenWeb, isTrue);

    await controller.openWeb();
    expect(asked, 1);
    expect(opened, [Uri.parse(url)]);
    expect(controller.notice, isNull);
    expect(controller.info, 'Retaguarda aberta no navegador.');
    expect(controller.cart.lines, hasLength(1));

    // O endereço não muda: a segunda vez não pergunta de novo à central.
    await controller.openWeb();
    expect(asked, 1);
    expect(opened, [Uri.parse(url), Uri.parse(url)]);
  });

  test('sem internet avisa que precisa de conexão; o resto vira "não pode ser aberta agora"', () async {
    await controller.login('3', '2468');
    for (final (error, code) in <(Object, String)>[
      (const ApiException('FA001'), 'FA263'),
      (const ApiException('FA008'), 'FA263'),
      (TimeoutException('sem resposta'), 'FA263'),
      (const ApiException('FA262'), 'FA262'),
      (const ApiException('FA000'), 'FA262'),
    ]) {
      failure = error;
      await controller.openWeb();
      expect(noticeCode(), code);
    }
    expect(opened, isEmpty);
  });

  test('endereço estranho ou navegador que não abre: avisa e não deixa passar', () async {
    await controller.login('3', '2468');
    for (final bad in ['', 'retaguarda.teste', 'file:///etc/passwd', 'javascript:alert(1)', 'https:///sem-host']) {
      answer = bad;
      await controller.openWeb();
      expect(noticeCode(), 'FA262', reason: bad);
    }
    expect(opened, isEmpty);

    answer = url;
    browserOpens = false;
    await controller.openWeb();
    expect(opened, hasLength(1));
    expect(noticeCode(), 'FA262');
  });

  test('toques seguidos pedem um endereço só', () async {
    await controller.login('3', '2468');
    await Future.wait([controller.openWeb(), controller.openWeb(), controller.openWeb()]);
    expect(asked, 1);
    expect(opened, hasLength(1));
  });

  testWidgets('Retaguarda no rodapé do menu, e Ctrl+W; sem internet o botão fica apagado', (tester) async {
    await tester.runAsync(() => controller.login('3', '2468'));
    controller.openShift(10000);
    await tester.runAsync(() => controller.identifySeller('3', '2468'));
    await tester.binding.setSurfaceSize(const Size(1800, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller, appVersion: '9.9.9')));
    await tester.pumpAndSettle();

    // Fora da barra de cima: no rodapé do menu, depois dos grupos.
    expect(find.byKey(const Key('web-open')), findsNothing);
    await openMenu(tester);
    expect(find.byKey(const Key('version-info')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('menu-system')), matching: find.byKey(const Key('web-open'))), findsNothing);
    await tester.tap(find.byKey(const Key('web-open')));
    await tester.pumpAndSettle();
    expect(opened, hasLength(1));
    // Escolheu: o menu fecha sozinho.
    expect(find.byKey(const Key('pos-menu')), findsNothing);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(opened, hasLength(2));

    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller, online: false)));
    await tester.pumpAndSettle();
    await openMenu(tester);
    expect(menuItem(tester, 'web-open').onPressed, isNull);
  });

  testWidgets('PDV sem a ligação com a central não mostra o botão', (tester) async {
    final bare = build(wired: false);
    await tester.runAsync(() => bare.login('3', '2468'));
    bare.openShift(10000);
    await tester.binding.setSurfaceSize(const Size(1800, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: bare)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('web-open')), findsNothing);
  });
}
