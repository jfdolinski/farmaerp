import 'package:farmaerp_pdv/core/text_fold.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:flutter_test/flutter_test.dart';

// Ajustes de desempenho do PDV que não podem mudar o resultado: a normalização do texto de busca,
// a configuração fiscal guardada em memória e os índices do banco local.

const branchId = '019a0000-0000-7000-8000-000000000005';
const seriesId = '019a0000-0000-7000-8000-0000000000a1';

PullItem fiscal(String name) => PullItem(
  type: 'fiscal',
  id: branchId,
  data: {
    'branch': {'id': branchId, 'name': name, 'state': 'SP'},
    'company': {'tax_regime': 1},
    'series': [
      {'id': seriesId, 'model': '65', 'series': 1, 'initial_number': 1, 'last_used_number': null},
    ],
  },
);

/// A normalização como era antes (um texto e uma expressão regular por letra): a referência.
String foldReference(String? value) {
  if (value == null || value.isEmpty) return '';
  const accents = {
    'á': 'a', 'à': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a',
    'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e',
    'í': 'i', 'ì': 'i', 'î': 'i', 'ï': 'i',
    'ó': 'o', 'ò': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o',
    'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u',
    'ç': 'c', 'ñ': 'n', 'ý': 'y', 'ÿ': 'y',
  };
  final buffer = StringBuffer();
  for (final rune in value.toLowerCase().runes) {
    final char = String.fromCharCode(rune);
    final plain = accents[char] ?? char;
    buffer.write(RegExp(r'[a-z0-9]').hasMatch(plain) ? plain : ' ');
  }
  return buffer.toString().replaceAll(RegExp(r' +'), ' ').trim();
}

void main() {
  group('texto de busca', () {
    test('dá o mesmo resultado de antes em nomes de produto, sinais, acentos e casos de borda', () {
      const samples = [
        'Dipirona SÓDICA 500mg, ação!', '  espaço   no começo e no fim  ', 'ÁÀÂÃÄÅ éèêë ÍÌÎÏ óòôõö ÚÙÛÜ çñ ýÿ',
        'AMOXICILINA + CLAVULANATO 875/125MG C/14 COMP.', 'Vitamina C 1g (efervescente) — 10un', '---', '   ', 'a', '9',
        'Ômega-3 1000mg', 'PARACETAMOL\t750MG\nGOTAS', 'Çaçá', 'ÿ', 'ß e ø não têm par', 'emoji 💊 no meio', 'İstanbul',
        '500', 'a.b.c', '..a..', 'ÁGUA OXIGENADA 10 VOL. 100ML', '"aspas" e \'apóstrofo\'', '',
      ];
      for (final sample in samples) {
        expect(foldText(sample), foldReference(sample), reason: sample);
      }
      expect(foldText(null), '');
      expect(foldText('Dipirona SÓDICA 500mg, ação!'), 'dipirona sodica 500mg acao');
    });
  });

  group('configuração fiscal lida muitas vezes', () {
    test('a leitura acompanha o que a sincronização grava e apaga', () {
      final database = LocalDatabase.inMemory();
      addTearDown(database.close);
      expect(database.fiscal, isNull);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Centro');
      // Lida de novo sem gravação no meio: o mesmo objeto, sem converter o JSON outra vez.
      expect(identical(database.fiscal, database.fiscal), isTrue);
      database.applyPage(PullPage(format: 1, until: '2', items: [fiscal('Loja Nova')]), now: DateTime.utc(2026, 12, 2));
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Nova');
      database.applyPage(
        PullPage(format: 1, until: '3', items: [PullItem(type: 'fiscal', id: branchId, data: null)]),
        now: DateTime.utc(2026, 12, 2),
      );
      expect(database.fiscal, isNull);
    });

    test('gravação desfeita não fica valendo na memória', () {
      final database = LocalDatabase.inMemory();
      addTearDown(database.close);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect(
        () => database.transaction(() {
          database.applyPage(PullPage(format: 1, until: '2', items: [fiscal('Loja Desfeita')]), now: DateTime.utc(2026, 12, 2));
          // Lida dentro da transação: enxerga o que acabou de ser gravado.
          expect((database.fiscal!['branch'] as Map)['name'], 'Loja Desfeita');
          throw StateError('falha depois de gravar');
        }),
        throwsStateError,
      );
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Centro');
    });

    test('gravação feita direto no banco, por fora das funções, também aparece na leitura seguinte', () {
      final raw = LocalDatabase.migratedInMemory(35);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Centro');
      raw.execute("UPDATE fiscal SET data = '{\"branch\":{\"name\":\"Por fora\"}}'");
      expect((database.fiscal!['branch'] as Map)['name'], 'Por fora');
      raw.execute('DELETE FROM fiscal');
      expect(database.fiscal, isNull);
    });

    test('quem lê não consegue alterar a configuração guardada', () {
      final database = LocalDatabase.inMemory();
      addTearDown(database.close);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect(() => database.fiscal!['branch'] = 'outra', throwsUnsupportedError);
    });
  });

  group('índices do banco local', () {
    test('a última versão tem os índices, e as consultas deles não varrem mais a tabela', () {
      final raw = LocalDatabase.migratedInMemory(34);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      final indexes = raw.select("SELECT name FROM sqlite_master WHERE type = 'index'").map((row) => row['name']).toSet();
      expect(
        indexes,
        containsAll(['nfce_document_status_idx', 'sale_code_idx', 'sale_return_sale_idx', 'sale_return_code_idx', 'outbox_kind_idx']),
      );
      String plan(String sql) => raw.select('EXPLAIN QUERY PLAN $sql').map((row) => row['detail']).join(' | ');
      expect(plan("SELECT count(*), min(emitted_at) FROM nfce_document WHERE status = 'contingency'"), contains('nfce_document_status_idx'));
      expect(
        plan("SELECT * FROM nfce_document WHERE status IN ('contingency', 'pending') ORDER BY emitted_at LIMIT 10"),
        contains('nfce_document_status_idx'),
      );
      expect(plan("SELECT * FROM sale WHERE code = '1-000001' LIMIT 1"), contains('sale_code_idx'));
      expect(plan('SELECT SUM(total_cents) FROM sale_return WHERE sale_id = zeroblob(16)'), contains('sale_return_sale_idx'));
      expect(plan("SELECT * FROM sale_return WHERE code = 'D1' AND destination = 'cash' AND paid = 0 LIMIT 1"), contains('sale_return_code_idx'));
      expect(plan("SELECT payload FROM outbox WHERE kind = 'credit_payment'"), contains('outbox_kind_idx'));
    });
  });
}
