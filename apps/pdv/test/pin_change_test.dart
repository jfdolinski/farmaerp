import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pin.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart' show ApiException;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pos_test.dart' show FakePrinter, hashFor;

// PIN com regra e prazo pelo perfil: a regra em Dart igual à da central, o vencimento e a troca no caixa.

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';

void main() {
  group('regra do PIN', () {
    test('simples aceita de 1 a 6 números; médio é a regra de antes; forte exige 6 diferentes sem sequência', () {
      for (final pin in ['1', '11', '1111', '1234', '123456']) {
        expect(isAcceptablePin(pin, 'simple'), isTrue, reason: pin);
      }
      for (final pin in ['', '1234567', '12a']) {
        expect(isAcceptablePin(pin, 'simple'), isFalse, reason: pin);
      }
      expect(isAcceptablePin('1357', 'medium'), isTrue);
      for (final pin in ['1', '1111', '1234', '9876']) {
        expect(isAcceptablePin(pin, 'medium'), isFalse, reason: pin);
      }
      expect(isAcceptablePin('285193', 'strong'), isTrue);
      for (final pin in ['28519', '285198', '123456', '111111']) {
        expect(isAcceptablePin(pin, 'strong'), isFalse, reason: pin);
      }
      expect([pinRuleError('simple'), pinRuleError('medium'), pinRuleError('strong')], ['FA641', 'FA965', 'FA642']);
    });

    test('vence pelo prazo; um dia de tolerância; sem prazo ou sem data, não vence', () {
      final setAt = DateTime.utc(2026, 11, 1, 10);
      expect(pinAge(setAt: setAt, maxAgeDays: 30, now: DateTime.utc(2026, 11, 30, 10)), PinAge.current);
      expect(pinAge(setAt: setAt, maxAgeDays: 30, now: DateTime.utc(2026, 12, 1, 10)), PinAge.expiredGrace);
      expect(pinAge(setAt: setAt, maxAgeDays: 30, now: DateTime.utc(2026, 12, 2, 10)), PinAge.expired);
      expect(pinAge(setAt: setAt, maxAgeDays: null, now: DateTime.utc(2030, 1, 1)), PinAge.current);
      expect(pinAge(setAt: null, maxAgeDays: 30, now: DateTime.utc(2030, 1, 1)), PinAge.current);
      expect(pinDue(setAt: setAt, maxAgeDays: 30), DateTime.utc(2026, 12, 1, 10));
    });
  });

  group('troca do PIN vencido no caixa', () {
    late LocalDatabase database;
    late DateTime now;
    late String hash;
    final calls = <List<String>>[];
    late Future<({String pinHash, DateTime pinSetAt})> Function(String, String, String) answer;

    setUpAll(() async {
      hash = await hashFor('2468');
    });

    LocalDatabase seeded({required String complexity, int? days = 30}) {
      final db = LocalDatabase.inMemory();
      db.applyPage(
        PullPage(format: 9, until: '1', items: [
          PullItem(type: 'fiscal', id: branchId, data: {
            'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
            'company': {'trade_name': 'Farmácia Demonstração'},
            'series': const [],
          }),
          PullItem(type: 'user', id: operatorId, data: {
            'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [], 'permissions': const ['sales.sell'],
            'limits': const {}, 'pin_hash': hash, 'pin_set_at': '2026-11-01T10:00:00.000Z',
            'pin_policy': {'complexity': complexity, 'max_age_days': days},
          }),
        ]),
        now: DateTime.utc(2026, 11, 1, 10),
      );
      return db;
    }

    PosController controllerFor(LocalDatabase db) => PosController(
      database: db,
      auth: PosAuth(database: db, clock: () => now),
      printer: () => FakePrinter(),
      terminalNumber: () => 1,
      clock: () => now,
      changePin: (userId, current, next) {
        calls.add([userId, current, next]);
        return answer(userId, current, next);
      },
    );

    setUp(() {
      calls.clear();
      database = seeded(complexity: 'medium');
      now = DateTime.utc(2026, 11, 20, 10);
      answer = (_, _, _) async => (pinHash: hash, pinSetAt: now);
    });
    tearDown(() => database.close());

    test('a regra e a data do PIN descem da central; a regra desconhecida vira simples', () {
      final user = database.userByCode(3)!;
      expect([user.pinComplexity, user.pinMaxAgeDays, user.pinSetAt], ['medium', 30, DateTime.utc(2026, 11, 1, 10)]);
      final other = seeded(complexity: 'impossivel', days: -5);
      expect([other.userByCode(3)!.pinComplexity, other.userByCode(3)!.pinMaxAgeDays], ['simple', null]);
      other.close();
    });

    test('PIN em dia entra direto', () async {
      final controller = controllerFor(database);
      await controller.login('3', '2468');
      expect(controller.operator?.id, operatorId);
      expect(controller.pinChange, isNull);
    });

    test('vencido pede o novo: confere a confirmação, a regra e se é diferente; troca e entra com o novo', () async {
      now = DateTime.utc(2026, 12, 5, 10);
      final controller = controllerFor(database);
      await controller.login('3', '2468');
      expect(controller.operator, isNull);
      expect(controller.pinChange?.user.id, operatorId);
      expect(controller.pinChange?.grace, isFalse);

      await controller.changeExpiredPin('1357', '1358');
      expect(controller.notice?.reference.replaceFirst('Código ', ''), 'FA645');
      await controller.changeExpiredPin('1234', '1234');
      expect(controller.notice?.reference.replaceFirst('Código ', ''), 'FA965');
      await controller.changeExpiredPin('2468', '2468');
      expect(controller.notice?.reference.replaceFirst('Código ', ''), 'FA643');
      expect(calls, isEmpty);

      final newHash = await hashFor('1357');
      answer = (_, _, _) async => (pinHash: newHash, pinSetAt: now);
      await controller.changeExpiredPin('1357', '1357');
      expect(calls, [
        [operatorId, '2468', '1357'],
      ]);
      expect(controller.operator?.id, operatorId);
      expect(controller.pinChange, isNull);
      expect(controller.info, contains('PIN trocado'));
      // O caixa guardou o hash e a data novos: o PIN novo entra, o velho não.
      final saved = database.userByCode(3)!;
      expect([saved.pinHash, saved.pinSetAt], [newHash, now]);
      controller.logout();
      await controller.login('3', '1357');
      expect(controller.operator?.id, operatorId);
    });

    test('sem internet: no dia de tolerância entra e avisa; depois dele, não entra', () async {
      answer = (_, _, _) async => throw const ApiException('FA001');
      now = DateTime.utc(2026, 12, 1, 15);
      final controller = controllerFor(database);
      await controller.login('3', '2468');
      expect(controller.pinChange?.grace, isTrue);
      await controller.changeExpiredPin('1357', '1357');
      expect(controller.operator?.id, operatorId);
      expect(controller.info, contains('Sem internet'));

      controller.logout();
      now = DateTime.utc(2026, 12, 3, 10);
      await controller.login('3', '2468');
      expect(controller.pinChange?.grace, isFalse);
      await controller.changeExpiredPin('1357', '1357');
      expect(controller.operator, isNull);
      expect(controller.notice?.reference.replaceFirst('Código ', ''), 'FA644');
      // A central recusou (o forte repetindo, por exemplo): mostra o motivo dela.
      answer = (_, _, _) async => throw const ApiException('FA642');
      await controller.changeExpiredPin('1357', '1357');
      expect(controller.notice?.reference.replaceFirst('Código ', ''), 'FA642');
      // Voltar desiste da troca.
      controller.cancelPinChange();
      expect(controller.pinChange, isNull);
    });
    testWidgets('tela: o PIN vencido abre o formulário com a regra; trocar entra no caixa', (tester) async {
      now = DateTime.utc(2026, 12, 5, 10);
      final controller = controllerFor(database);
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.runAsync(() => controller.login('3', '2468'));
      await tester.pump();
      expect(find.byKey(const Key('expired-pin-rule')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('expired-pin-new')), '1357');
      await tester.enterText(find.byKey(const Key('expired-pin-confirmation')), '1357');
      await tester.runAsync(() => controller.changeExpiredPin('1357', '1357'));
      await tester.pump();
      expect(controller.operator?.id, operatorId);
      expect(find.byKey(const Key('expired-pin-rule')), findsNothing);
      await tester.binding.setSurfaceSize(null);
    });
  });
}
