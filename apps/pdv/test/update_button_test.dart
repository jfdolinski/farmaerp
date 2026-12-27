import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/pos/update_dialog.dart';
import 'package:farmaerp_pdv/update/pdv_updater.dart';
import 'package:farmaerp_pdv/update/update_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'controlled_test.dart' show seeded, synced, user;
import 'controlled_test.dart' as controlled;
import 'pos_test.dart' show FakePrinter, hashFor;
import 'menu_helper.dart';

const updaterId = '019a0000-0000-7000-8000-0000000000e1';

/// Atualização falsa: o que a busca devolve, se baixa a versão e quantas vezes instalou.
class FakeUpdater implements PdvUpdater {
  FakeUpdater({this.canApplyHere = true});

  final ready = ValueNotifier<String?>(null);

  @override
  ValueListenable<String?> get readyVersion => ready;

  @override
  String get currentVersion => '0.2.137';

  @override
  bool canApplyHere;

  @override
  bool confirmedByDevice = false;

  /// O Android não abriu a instalação.
  bool installFails = false;

  UpdateCheck next = UpdateCheck.upToDate;
  String? downloads;
  int checks = 0;
  int applied = 0;

  @override
  Future<UpdateCheck> checkNow() async {
    checks += 1;
    if (next == UpdateCheck.ready) ready.value = downloads;
    return next;
  }

  @override
  Future<void> applyNow() async {
    applied += 1;
    if (installFails) throw PlatformException(code: 'install');
  }
}

void main() {
  late LocalDatabase database;
  late FakeUpdater updater;
  late PosController controller;

  setUpAll(() async {
    controlled.pin = await hashFor('2468');
  });

  setUp(() {
    database = seeded();
    database.applyPage(
      PullPage(format: 3, until: '11', items: [user(updaterId, 11, 'Gerente Atualiza', const ['sales.sell', 'pdv.sale_item_remove', 'pdv.sale_item_reduce', 'pdv.update'])]),
      now: synced,
    );
    updater = FakeUpdater();
    final now = synced.add(const Duration(minutes: 5));
    controller = PosController(
      database: database,
      auth: PosAuth(database: database, clock: () => now),
      printer: FakePrinter.new,
      terminalNumber: () => 1,
      clock: () => now,
      updater: updater,
    );
  });
  tearDown(() => database.close());

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');

  Future<void> login(String code) async {
    await controller.login(code, '2468');
    controller.openShift(0);
  }

  test('sem a permissão "Atualizar o PDV" o botão não aparece e nada é feito', () async {
    await login('3');
    expect(controller.canUpdatePdv, isFalse);
    expect(await controller.checkPdvUpdate(), isNull);
    expect(noticeCode(), 'FA287');
    expect(updater.checks, 0);
  });

  test('com a permissão: busca na hora, instala a versão pronta; com venda em andamento, espera', () async {
    await login('11');
    expect(controller.canUpdatePdv, isTrue);
    expect(await controller.checkPdvUpdate(), UpdateCheck.upToDate);
    updater
      ..next = UpdateCheck.ready
      ..downloads = '0.2.140';
    expect(await controller.checkPdvUpdate(), UpdateCheck.ready);
    expect(updater.readyVersion.value, '0.2.140');

    // Venda em andamento: nem busca nem instala.
    controller.scan('7890000000086');
    expect(controller.updateBlockedCode, 'FA284');
    await controller.applyPdvUpdate();
    expect([noticeCode(), updater.applied], ['FA284', 0]);
    controller.remove(controller.cart.lines.single);

    await controller.applyPdvUpdate();
    expect(updater.applied, 1);
  });

  test('Android: se a instalação não abre, avisa com código e o PDV continua', () async {
    await login('11');
    updater
      ..confirmedByDevice = true
      ..installFails = true
      ..ready.value = '0.2.140';
    await controller.applyPdvUpdate();
    expect([noticeCode(), updater.applied], ['FA399', 1]);
  });

  testWidgets('Android: a janela explica a confirmação do aparelho', (tester) async {
    await tester.runAsync(() => login('11'));
    updater
      ..confirmedByDevice = true
      ..ready.value = '0.2.140';
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    await openMenu(tester);
    await tester.tap(find.byKey(const Key('update-open')));
    await tester.pumpAndSettle();
    expect(findTextContaining('confirme em Atualizar na janela do Android'), findsOneWidget);
    expect(findTextContaining('abrir sozinho'), findsNothing);
  });

  test('falha na busca avisa com código; a segunda janela não instala', () async {
    await login('11');
    updater.next = UpdateCheck.failed;
    expect(await controller.checkPdvUpdate(), UpdateCheck.failed);
    expect(noticeCode(), 'FA286');
    updater.canApplyHere = false;
    expect(controller.updateBlockedCode, 'FA285');
    await controller.applyPdvUpdate();
    expect(updater.applied, 0);
  });

  testWidgets('botão Atualizar na barra abre a janela; a faixa avisa a versão pronta', (tester) async {
    await tester.runAsync(() => login('11'));
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => UpdateBanner(readyVersion: updater.readyVersion, child: child!),
      home: PosScreen(controller: controller),
    ));
    expect(find.byKey(const Key('update-banner')), findsNothing);
    updater
      ..next = UpdateCheck.ready
      ..downloads = '0.2.140';
    await openMenu(tester);
    await tester.tap(find.byKey(const Key('update-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('update-dialog')), findsOneWidget);
    expect(findTextContaining('A versão 0.2.140 está pronta'), findsOneWidget);
    expect(find.byKey(const Key('update-banner')), findsOneWidget);
    expect(findTextContaining('Atualização disponível: versão 0.2.140'), findsOneWidget);
    await tester.tap(find.byKey(const Key('update-install')));
    await tester.pumpAndSettle();
    expect(updater.applied, 1);
  });
}
