import 'dart:convert';

import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:flutter_test/flutter_test.dart';

// As regras de desconto são lidas a cada item da venda e a cada produto da busca. A conversão do
// JSON é reaproveitada enquanto o texto gravado for o mesmo, sem poder mudar o que a leitura devolve.

String ruleId(int n) => '019b0000-0000-7000-8000-${n.toString().padLeft(12, '0')}';

PullItem rule(int n, String name, {int percent = 10}) => PullItem(
  type: 'discount_rule',
  id: ruleId(n),
  data: {
    'id': ruleId(n),
    'name': name,
    'kind': 'product',
    'percent': percent,
    'targets': [
      {'level': 'manufacturer', 'target_id': 'M$n'},
    ],
  },
);

void apply(LocalDatabase database, String until, List<PullItem> items) =>
    database.applyPage(PullPage(format: 4, until: until, items: items), now: DateTime.utc(2026, 12, 3));

/// As regras como eram lidas antes: tudo convertido de novo a cada leitura.
List<Map<String, dynamic>> reference(LocalDatabase database, dynamic raw) => [
  for (final row in raw.select('SELECT data FROM discount_rule')) (jsonDecode(row['data'] as String) as Map).cast<String, dynamic>(),
];

void main() {
  test('a leitura dá o mesmo de antes e acompanha inclusão, alteração e retirada', () {
    final raw = LocalDatabase.migratedInMemory(LocalDatabase.inMemory().schemaVersion);
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.discountRules, isEmpty);

    apply(database, '1', [rule(1, 'Fabricante 1'), rule(2, 'Fabricante 2'), rule(3, 'Fabricante 3')]);
    expect(database.discountRules, reference(database, raw));
    expect(database.discountRules, hasLength(3));

    apply(database, '2', [rule(2, 'Fabricante 2', percent: 25)]);
    expect(database.discountRules, reference(database, raw));
    expect(database.discountRules.firstWhere((item) => item['id'] == ruleId(2))['percent'], 25);

    apply(database, '3', [PullItem(type: 'discount_rule', id: ruleId(1))]);
    expect(database.discountRules, reference(database, raw));
    expect(database.discountRules.map((item) => item['name']), isNot(contains('Fabricante 1')));

    // Voltou ao texto de antes: vale o que está gravado agora.
    apply(database, '4', [rule(2, 'Fabricante 2')]);
    expect(database.discountRules.firstWhere((item) => item['id'] == ruleId(2))['percent'], 10);
    expect(database.discountRules, reference(database, raw));
  });

  test('sem mudança no banco, a regra não é convertida de novo; a que mudou, sim', () {
    final database = LocalDatabase.inMemory();
    addTearDown(database.close);
    apply(database, '1', [rule(1, 'Fabricante 1'), rule(2, 'Fabricante 2')]);
    final first = database.discountRules;
    final again = database.discountRules;
    expect(identical(first[0], again[0]), isTrue);
    expect(identical(first[1], again[1]), isTrue);
    apply(database, '2', [rule(2, 'Fabricante 2', percent: 30)]);
    final after = database.discountRules;
    final kept = after.firstWhere((item) => item['id'] == ruleId(1));
    final changed = after.firstWhere((item) => item['id'] == ruleId(2));
    expect(identical(kept, first.firstWhere((item) => item['id'] == ruleId(1))), isTrue);
    expect(changed['percent'], 30);
  });

  test('gravação desfeita e gravação direto no banco aparecem na leitura seguinte', () {
    final raw = LocalDatabase.migratedInMemory(LocalDatabase.inMemory().schemaVersion);
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    apply(database, '1', [rule(1, 'Fabricante 1')]);
    expect(
      () => database.transaction(() {
        apply(database, '2', [rule(1, 'Desfeita', percent: 99), rule(2, 'Também desfeita')]);
        expect(database.discountRules.map((item) => item['name']), containsAll(['Desfeita', 'Também desfeita']));
        throw StateError('falha depois de gravar');
      }),
      throwsStateError,
    );
    expect(database.discountRules.single['name'], 'Fabricante 1');

    raw.execute("UPDATE discount_rule SET data = '{\"id\":\"x\",\"name\":\"Por fora\"}'");
    expect(database.discountRules.single['name'], 'Por fora');
    raw.execute('DELETE FROM discount_rule');
    expect(database.discountRules, isEmpty);
  });

  test('quem lê não consegue alterar a regra guardada', () {
    final database = LocalDatabase.inMemory();
    addTearDown(database.close);
    apply(database, '1', [rule(1, 'Fabricante 1')]);
    expect(() => database.discountRules.single['percent'] = 100, throwsUnsupportedError);
    expect(database.discountRules.single['percent'], 10);
  });

  test('com duzentas regras, ler de novo fica mais rápido que converter tudo', () {
    final raw = LocalDatabase.migratedInMemory(LocalDatabase.inMemory().schemaVersion);
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    apply(database, '1', [for (var n = 1; n <= 200; n++) rule(n, 'Regra de desconto número $n')]);
    int micros(void Function() run) {
      run();
      final watch = Stopwatch()..start();
      for (var i = 0; i < 50; i++) {
        run();
      }
      return watch.elapsedMicroseconds ~/ 50;
    }

    final before = micros(() => reference(database, raw));
    final after = micros(() => database.discountRules);
    // ignore: avoid_print
    print('leitura das regras: $before µs antes, $after µs agora');
    expect(after, lessThan(before));
  });
}
